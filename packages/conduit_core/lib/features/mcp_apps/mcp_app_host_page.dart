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
/// of each `theme` the host sends. Chromium gives a frame whose page has another
/// scheme a ground of its own: an app that follows the theme stands on the chat,
/// and one that stays light in the dark can be read. WebKit gives none: there
/// both stand on the chat.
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
  const follow = (payload) => {
    let message;
    try { message = JSON.parse(payload); } catch (_) { return; }
    const context = message.method === 'ui/notifications/host-context-changed'
      ? message.params : message.result?.hostContext;
    if (['light', 'dark'].includes(context?.theme)) {
      frame().style.colorScheme = context.theme;
    }
  };
  let port = null;
  window.addEventListener('message', (event) => {
    if (event.source !== app()) return;
    if (!port) {
      if (event.data !== 'conduit:app' || !event.ports[0]) return;
      port = event.ports[0];
      port.onmessage = (message) => {
        if (typeof message.data === 'string') toHost(message.data);
      };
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
        record.target.style.touchAction)) {
      reportRects(true);
    }
  }).observe(document, {childList: true, subtree: true, attributes: true,
    attributeOldValue: true, attributeFilter: ['class', 'style']});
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
    if (style) setTimeout(() => style.remove(), 300);
    let message;
    try { message = JSON.parse(data.host); } catch (_) { return; }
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
  ($pageLinksFunction)(openLink, base);
  window.open = (url) => {
    try { if (url) openLink(new URL(url, base()).href); } catch (_) {}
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
