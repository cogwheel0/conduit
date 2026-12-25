// A page's links as `blocked_links` cases, tapped under the script given as
// `linksScript`. Just enough of a browser: a tap runs the listeners down to
// the link and up again, with a microtask turn after each, as an engine does.
const listeners = new Map();
const listen = (node) => {
  const own = [];
  listeners.set(node, own);
  node.addEventListener = (type, run, options) => {
    const capture = options === true;
    if (!own.some((l) => l.run === run && l.type === type && l.capture === capture)) {
      own.push({ type, run, capture, once: options?.once === true });
    }
  };
  node.removeEventListener = (type, run) => {
    const at = own.findIndex((l) => l.run === run && l.type === type && !l.capture);
    if (at >= 0) own.splice(at, 1);
  };
  return node;
};

let told = [];
const part = (id, localName = 'p') => ({
  localName, id, scrollIntoView: () => told.push(`scroll ${id}`),
});
const parts = { end: part('end'), 'café': part('café') };
globalThis.document = {
  documentElement: {
    ...part('top', 'html'),
    append: (script) => told.push(`run ${script.textContent} ${script.nonce}`),
  },
  createElement: (localName) => ({ localName, remove() {} }),
  getElementById: (id) => parts[id] ?? null,
  getElementsByName: (name) => name === 'old' ? [part('field', 'input'), part('old', 'a')] : [],
};
globalThis.location = { set hash(value) { told.push(`hash ${value}`); } };
globalThis.window = listen({ open: (url, target) => told.push(`open ${url} ${target}`) });
globalThis.Element = class {
  attachShadow({ mode }) { return listen({ mode }); }
};
(0, eval)(linksScript);

const tap = async (attributes, { type = 'click', button = 0, onLink, within } = {}) => {
  told = [];
  const link = listen({
    localName: 'a',
    getAttribute: (name) => attributes[name] ?? null,
    getAttributeNS: (_, name) => attributes[`xlink:${name}`] ?? null,
    hasAttribute: (name) => name in attributes,
  });
  if (onLink) link.addEventListener('click', onLink);
  const inner = [listen({ localName: 'b' }), link];
  const root = within && new Element().attachShadow({ mode: within });
  const path = [...inner, ...(root ? [root] : []), window];
  let at;
  const event = {
    type, button, defaultPrevented: false, stopped: false,
    // A closed tree is told of only to what listens in it.
    composedPath: () => within === 'closed' && at === window ? [window] : path,
    preventDefault() { this.defaultPrevented = true; },
    stopPropagation() { this.stopped = true; },
    stopImmediatePropagation() { this.stopped = true; },
  };
  const visit = async (node, capture) => {
    at = node;
    for (const l of [...listeners.get(node)]) {
      if (l.type !== type || l.capture !== capture) continue;
      if (l.once) node.removeEventListener(type, l.run);
      l.run(event);
      await null;
    }
  };
  for (const node of [...path].reverse()) if (!event.stopped) await visit(node, true);
  for (const node of path) if (!event.stopped) await visit(node, false);
  // What is left to the browser would leave the page.
  if (!event.defaultPrevented) told.push('left');
  return told.join(', ');
};

const out = {};
const cases = {
  part: [{ href: '#end' }],
  'anchor by name': [{ href: '#old' }],
  encoded: [{ href: '#caf%C3%A9' }],
  'badly encoded': [{ href: '#%E0%A4%A' }],
  top: [{ href: '#' }],
  'no such part': [{ href: '#nowhere' }],
  outside: [{ href: ' https://harbour.example/tides ' }],
  'two slashes': [{ href: '//harbour.example/tides' }],
  drawing: [{ 'xlink:href': 'https://harbour.example/svg' }],
  middle: [{ href: 'https://harbour.example/tides' }, { type: 'auxclick', button: 1 }],
  'right button': [{ href: 'https://harbour.example/tides' }, { type: 'auxclick', button: 2 }],
  beside: [{ href: 'other.html' }],
  empty: [{ href: '' }],
  download: [{ href: 'https://harbour.example/tides.csv', download: '' }],
  data: [{ href: 'data:text/html,hi' }],
  blob: [{ href: 'blob:null/1' }],
  about: [{ href: 'about:blank' }],
  script: [{ href: 'javascript:show("a%20b")' }],
  'script in capitals': [{ href: 'JavaScript:go()' }],
  'in an open shadow tree': [{ href: '#end' }, { within: 'open' }],
  'in a closed one': [{ href: 'https://harbour.example/tides' }, { within: 'closed' }],
  'no link': [{}],
  cancelled: [{ href: '#end' }, { onLink: (e) => e.preventDefault() }],
  'kept from the window': [{ href: '#end' }, { onLink: (e) => e.stopPropagation() }],
  'kept, then cancelled': [{ href: '#end' }, {
    onLink: (e) => { e.stopPropagation(); e.preventDefault(); },
  }],
};
(async () => {
  for (const [name, [attributes, how]] of Object.entries(cases)) out[name] = await tap(attributes, how);
  console.log(JSON.stringify(out));
})();
