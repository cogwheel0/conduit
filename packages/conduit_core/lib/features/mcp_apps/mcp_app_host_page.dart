/// The page a web view loads for an MCP App: a host page of Conduit's with the
/// app in a frame, as Open WebUI's web client shows one (`MCPApp.svelte`).
///
/// A trust boundary. The frame is sandboxed without `allow-same-origin`: an
/// origin of its own that no page shares, so no storage or cookies, and no
/// other frame can be looked into. The app reaches Conduit over a message port
/// alone, which the first script of its document opens before the app runs and
/// keeps: neither a site shown in one of the app's frames nor a page that takes
/// the app's place has it. The app's scripts run only with
/// [pageScriptNoncesScript] in every frame.
library;

import 'dart:convert';

import '../web_embed/page_scripts.dart';
import '../web_embed/web_embed_document.dart' show escapeHtmlAttribute;
import 'mcp_app_document.dart';
import 'mcp_app_host.dart' show kMcpAppMaxCanvasRects;
import 'openwebui_mcp_app.dart';

/// The host page for [resource], its frame named [title].
///
/// [bridge] is a JavaScript expression for a function that hands the host one
/// message as JSON text (the web view's native bridge). The host sends one the
/// other way by calling the global function [deliverName] with its JSON text.
///
/// The frame has the host's colour scheme, [dark] to begin with and then the one
/// of each `theme` the host sends. An app that follows the theme stands on the
/// chat. One that keeps to the other scheme gets a ground of that, to be read
/// on: Chromium gives it by itself, WebKit none, so the page does.
String mcpAppHostPage(
  OpenWebUiMcpAppResource resource, {
  required String title,
  required String bridge,
  required String deliverName,
  required bool dark,
}) {
  final relay =
      '''
(() => {
  'use strict';
  const toHost = $bridge;
  const frame = () => document.getElementById('mcp-app');
  const app = () => frame().contentWindow;
  // What the app is to be read on, or null: a ground of its own, or any.
  const ground = (reads) => {
    const {style} = frame();
    style.background = !reads || reads === style.colorScheme ? ''
      : reads === 'light' ? '#fff' : '#121212';
  };
  const follow = (payload) => {
    let message;
    try { message = JSON.parse(payload); } catch (_) { return; }
    const context = message.method === 'ui/notifications/host-context-changed'
      ? message.params : message.result?.hostContext;
    if (!['light', 'dark'].includes(context?.theme)) return;
    const {style} = frame();
    // The app may ask for the context again, and has nothing new to follow.
    if (context.theme === style.colorScheme) return;
    style.colorScheme = context.theme;
    // Until the app has had the time to follow, and says so.
    ground(null);
  };
  let port = null;
  window.addEventListener('message', (event) => {
    if (event.source !== app()) return;
    if (!port) {
      if (event.data !== 'conduit:app' || !event.ports[0]) return;
      port = event.ports[0];
      port.onmessage = (message) => {
        if (typeof message.data === 'string') toHost(message.data);
        else if (message.data && 'reads' in message.data) ground(message.data.reads);
      };
    } else if (event.data === 'conduit:app') {
      // A page in the app's place: it gets no port, so it can't say what it is
      // to be read on, and begins with the frame's scheme.
      ground(null);
    } else if (event.data && event.data.jsonrpc === '2.0') {
      // Posted to `window.top`, which the app's page can't stand in for. Its
      // own script takes it back, if the app is still there.
      port.postMessage({top: event.data});
    }
  });
  Object.defineProperty(window, ${jsonEncode(deliverName)}, {
    value: (payload) => {
      if (!port || typeof payload !== 'string') return;
      follow(payload);
      port.postMessage({host: payload});
    },
    writable: false,
    configurable: false,
  });
})();
''';
  return '<!doctype html><html><head><meta charset="utf-8">'
      '<meta name="viewport" content="width=device-width, initial-scale=1">'
      '<style>html,body{margin:0;padding:0;height:100%;overflow:hidden;'
      'background:transparent}#mcp-app{display:block;width:100%;height:100%;'
      'border:0;background:transparent}</style></head><body>'
      '<script nonce="$kPageScriptNonce">'
      '${relay.replaceAll('</', r'<\/')}</script>'
      '<iframe id="mcp-app" sandbox="allow-scripts allow-forms" '
      'allow="clipboard-write *; fullscreen *" referrerpolicy="no-referrer" '
      'style="color-scheme:${dark ? 'dark' : 'light'}" '
      'title="${escapeHtmlAttribute(title)}" '
      'srcdoc="${escapeHtmlAttribute(mcpAppFrameDocument(resource))}"></iframe>'
      '</body></html>';
}

/// The app's own document: the server's policy, narrowed to the page's own
/// scripts and those from the hosts it declared, the frame's script, then the
/// app's page.
String mcpAppFrameDocument(OpenWebUiMcpAppResource resource) {
  final policy = pageScriptPolicy(
    hosts: [
      'blob:',
      for (final host in resource.declaredDomains('resourceDomains'))
        // A word of a policy, and no more than one.
        if (RegExp(r"^[^\s;,']+$").hasMatch(host)) host,
    ],
  );
  return mcpAppPageDocument(
      resource,
      head:
          '<meta http-equiv="Content-Security-Policy" '
          'content="${escapeHtmlAttribute(policy)}">'
          '<style>:root{column-rule-color:Canvas}</style>'
          '<style>:where(:root){color-scheme:light dark}</style>'
          '<script nonce="$kPageScriptNonce">'
          '${mcpAppFrameScript().replaceAll('</', r'<\/')}</script>',
  );
}

/// The first script of the app's document. It gives the page a stand-in
/// `window.parent`: what the app posts there goes to Conduit over the port, and
/// Conduit's messages arrive as `message` events from that parent. Windows and
/// device access are refused; a tapped link and `window.open` ask Conduit. A
/// form's submit still reaches the app's own handlers, but it loads no page.
String mcpAppFrameScript() =>
    '''
(() => {
  'use strict';
  const page = window.parent;
  // Until the app has heard the theme and could follow it, its page has the
  // frame's scheme: it would flash on a ground of its own.
  let starting = document.currentScript?.previousElementSibling;
  const {port1: port, port2: theirs} = new MessageChannel();
  // Whether the page is to be read on light or on dark, and null where its text
  // would not show on the ground of its own scheme. The root's column rule,
  // which draws nothing, holds that ground's colour.
  let settled = false;
  let paint;
  const isLight = (color) => {
    paint ??= Object.assign(document.createElement('canvas'),
      {width: 1, height: 1}).getContext('2d', {willReadFrequently: true});
    paint.clearRect(0, 0, 1, 1);
    paint.fillStyle = color;
    paint.fillRect(0, 0, 1, 1);
    const [red, green, blue] = paint.getImageData(0, 0, 1, 1).data;
    return red * 0.3 + green * 0.59 + blue * 0.11 > 127;
  };
  // A colour on its way to another says nothing, and one that never settles
  // would have the ground come and go.
  const isMoving = (element) => element.getAnimations().some(
    ({playState, effect}) => playState === 'running' && effect.getKeyframes()
      .some((frame) => 'color' in frame || 'columnRuleColor' in frame));
  const look = () => {
    const root = document.documentElement;
    const body = document.body ?? root;
    if (!settled || isMoving(root) || isMoving(body)) return;
    const ground = isLight(getComputedStyle(root).columnRuleColor);
    const text = isLight(getComputedStyle(body).color);
    port.postMessage({reads: ground === text ? null : ground ? 'light' : 'dark'});
  };
  // Once nothing has changed for a while, or a second after the first change: a
  // script may do it at every frame. By a timer, as a page off screen may draw
  // none.
  let lookAt = null;
  let since;
  const lookSoon = () => {
    const now = performance.now();
    if (lookAt === null) since = now;
    else if (now - since > 900) return;
    clearTimeout(lookAt);
    lookAt = setTimeout(() => { lookAt = null; look(); }, 100);
  };
  // A stylesheet's own too, which doesn't bubble.
  addEventListener('load', lookSoon, true);
  const ofThePage = (node) => node === document.documentElement ||
    node === document.body;
  for (const type of ['transitionend', 'transitioncancel', 'animationend',
    'animationcancel']) {
    addEventListener(type, ({target}) => { if (ofThePage(target)) lookSoon(); });
  }
  // Explicit touch policies reserve vertical gestures for maps and DOM controls.
  // Ordinary charts/content retain browser vertical panning and scroll the chat.
  // A policy on <html> or <body> covers the whole page rather than marking a
  // canvas, and touch-action is not inherited, so the elements in it are read
  // on their own.
  let canvases = [];
  const findCanvases = () => {
    canvases = Array.from(document.querySelectorAll('body *')).filter(element => {
      const action = getComputedStyle(element).touchAction;
      return action !== 'auto' && action !== 'manipulation' &&
        !action.split(' ').some(value => ['pan-y', 'pan-up', 'pan-down'].includes(value));
    });
  };
  const canvasRects = () => canvases
    .map(element => {
      const r = element.getBoundingClientRect();
      return [r.x, r.y, r.width, r.height];
    }).filter(rect => rect[2] > 0 && rect[3] > 0)
    .slice(0, $kMcpAppMaxCanvasRects);
  let lastRects = '[]';
  const deliverToHost = (message) => {
    let rects;
    try {
      if (message.method === 'ui/notifications/size-changed') {
        // Offscreen pages can briefly lay out at zero width; keep the cached
        // height until their existing observer measures a real viewport.
        if (document.documentElement.clientWidth === 0) return;
        // Reuse the app's layout notifications; no extra resize observer/RPC.
        findCanvases();
        rects = canvasRects();
        message = {...message, params: {...message.params,
          _conduitCanvasRects: rects,
        }};
      }
      port.postMessage(JSON.stringify(message));
    } catch (_) { return; }
    if (rects) lastRects = JSON.stringify(rects);
  };
  let rectReportPending = false;
  let canvasesChanged = false;
  // At most once a frame, and only when a region moved.
  const reportRects = (changed) => {
    canvasesChanged = canvasesChanged || changed;
    if (rectReportPending) return;
    rectReportPending = true;
    requestAnimationFrame(() => {
      rectReportPending = false;
      if (canvasesChanged) findCanvases();
      canvasesChanged = false;
      const rects = canvasRects();
      const encoded = JSON.stringify(rects);
      if (encoded === lastRects) return;
      lastRects = encoded;
      deliverToHost({jsonrpc: '2.0', method: 'conduit/canvas-rects',
        params: {_conduitCanvasRects: rects}});
    });
  };
  new MutationObserver(records => {
    if (records.some(record => record.type === 'childList'
      ? [...record.addedNodes, ...record.removedNodes].some(node => node.nodeType === 1)
      : record.attributeName === 'class' ||
        (record.oldValue || '').includes('touch-action') ||
        record.target.style?.touchAction)) {
      reportRects(true);
    }
    if (records.some(({target}) => ofThePage(target) || target === document.head ||
        [target, target.parentNode].some((node) => node?.localName === 'style'))) {
      lookSoon();
    }
  }).observe(document, {childList: true, subtree: true, characterData: true,
    attributes: true, attributeOldValue: true, attributeFilter: ['class', 'style']});
  // A pane scrolling inside the page moves the regions in it without a resize.
  addEventListener('scroll', () => reportRects(false), {capture: true, passive: true});
  // A transform, an animation or a style sheet moves regions with no event to
  // follow, so they are measured again while there are any.
  setInterval(() => {
    if (canvases.length && !document.hidden) reportRects(false);
  }, 250);
  const isProtocol = (message) =>
    message && typeof message === 'object' && message.jsonrpc === '2.0';
  // The property stays replaceable, as a browser's is, so an app may use the
  // name itself.
  const host = Object.freeze({
    postMessage: (message) => { if (isProtocol(message)) deliverToHost(message); },
  });
  Object.defineProperty(window, 'parent',
    {value: host, writable: true, enumerable: true, configurable: true});
  port.onmessage = ({data}) => {
    if (data.top) return deliverToHost(data.top);
    const style = starting;
    starting = null;
    if (style) setTimeout(() => { style.remove(); settled = true; look(); }, 300);
    let message;
    try { message = JSON.parse(data.host); } catch (_) { return; }
    if (message.method === 'ui/notifications/host-context-changed') setTimeout(look, 300);
    const event = new MessageEvent('message', {data: message, origin: location.origin});
    // The constructor takes only a real window as the source.
    Object.defineProperty(event, 'source', {value: host});
    window.dispatchEvent(event);
  };
  page.postMessage('conduit:app', '*', [theirs]);
  const openLink = (url) =>
    deliverToHost({jsonrpc: '2.0', method: 'conduit/open-link', params: {url}});
  // An address without a site means one only under a `<base>` of the app's.
  const ownBase = document.baseURI;
  const base = () => document.baseURI === ownBase ? undefined : document.baseURI;
  const leadTo = ($pageLinksFunction)(openLink, base);
  window.open = (url) => {
    if (url) leadTo(String(url));
    return null;
  };
  // Cancelled first, before any of the app's handlers, which cannot undo it.
  addEventListener('submit', (event) => {
    event.preventDefault();
  }, true);
  const denied = () => Promise.reject(new DOMException('Denied', 'NotAllowedError'));
  const replace = (object, name, value) => {
    try { Object.defineProperty(object, name, {value, configurable: false}); } catch (_) {}
  };
  if (navigator.clipboard) {
    replace(navigator.clipboard, 'read', denied);
    replace(navigator.clipboard, 'readText', denied);
  }
  if (navigator.mediaDevices) replace(navigator.mediaDevices, 'getUserMedia', denied);
  if (navigator.geolocation) {
    replace(navigator.geolocation, 'getCurrentPosition', (_, error) => error && error({code: 1}));
    replace(navigator.geolocation, 'watchPosition', (_, error) => { error && error({code: 1}); return 0; });
  }
})();
''';
