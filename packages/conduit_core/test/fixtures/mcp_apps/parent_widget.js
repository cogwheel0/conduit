// A page whose app paints a sample unless it has a parent, and takes messages
// from that parent only, as many published MCP Apps do. Each UI runs it with
// its own bridge script in `bridgeScript` and that script's delivery function
// in `deliverName`; the value of the last line is what the app painted.
const listeners = [];
const painted = [];
const toHost = [];
const define = (name, value) =>
  Object.defineProperty(globalThis, name, {value, writable: true, configurable: true});

define('window', globalThis);
define('parent', globalThis);
define('location', {origin: 'https://mcp-app-synthetic.invalid'});
define('navigator', {});
define('document', {});
define('MutationObserver', class { observe() {} });
define('Element', class { attachShadow() {} });
define('setInterval', () => 0);
define('MessageEvent', class {
  constructor(type, init) { Object.assign(this, {type, source: null}, init); }
});
define('addEventListener', (type, listener) => listeners.push([type, listener]));
define('dispatchEvent', (event) =>
  listeners.filter(([type]) => type === event.type).forEach(([, listener]) => listener(event)));
define('postMessage', (data) =>
  dispatchEvent(new MessageEvent('message', {data, source: window, origin: location.origin})));

// The host: answers the handshake, then sends this call's result.
const receive = (payload) => {
  const message = JSON.parse(payload);
  toHost.push(message.method);
  const deliver = (answer) => window[deliverName](JSON.stringify({jsonrpc: '2.0', ...answer}));
  if (message.method === 'ui/initialize') deliver({id: message.id, result: {}});
  if (message.method === 'ui/notifications/initialized') {
    deliver({method: 'ui/notifications/tool-result', params: {structuredContent: {crate: 7}}});
  }
};
define('flutter_inappwebview', {callHandler: (name, token, payload) => receive(payload)});
define('webkit', {messageHandlers: {conduitHost: {postMessage: receive}}});

(0, eval)(bridgeScript);

const host = window.parent !== window ? window.parent : null;
if (!host) {
  painted.push('sample');
} else {
  window.addEventListener('message', (event) => {
    if (event.source !== host) return painted.push('a message from elsewhere');
    if (event.data.id === 'app-1') {
      host.postMessage({jsonrpc: '2.0', method: 'ui/notifications/initialized'}, '*');
    } else if (event.data.method === 'ui/notifications/tool-result') {
      painted.push(`crate ${event.data.params.structuredContent.crate}`);
    }
  });
  // Not the protocol's: no host answers it, and it is not the page's own.
  host.postMessage({hello: 'host'}, '*');
  host.postMessage({jsonrpc: '2.0', id: 'app-1', method: 'ui/initialize', params: {}}, '*');
}
`${painted.join(', ')} | ${toHost.join(', ')}`;
