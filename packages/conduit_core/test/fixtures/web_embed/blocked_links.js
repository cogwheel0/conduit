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
let tops = [];
// The page around the frame. What waits a while runs at once.
globalThis.setTimeout = (run) => run();
let clock = 0;
performance.now = () => clock;
globalThis.requestAnimationFrame = (run) => { clock += 16; run(); };
globalThis.parent = { postMessage: ({ type, top }) => told.push(`${type} ${top}`) };
const part = (id, localName = 'p') => ({
  localName, id, scrollIntoView: () => told.push(`scroll ${id}`),
  // Still moving when it is first looked at.
  getBoundingClientRect: () => ({ top: tops.length > 1 ? tops.shift() : tops[0] }),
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
  // The page's `<base>`, as `linksScript` gives it.
  querySelector: (what) => {
    const base = globalThis.base ?? {};
    const name = what.match(/^base\[(\w+)\]$/)[1];
    return name in base ? { getAttribute: (name) => base[name] ?? null } : null;
  },
};
globalThis.location = { set hash(value) { told.push(`hash ${value}`); } };
globalThis.window = listen({
  name: 'board', open: (url, target) => told.push(`open ${url} ${target}`),
});
globalThis.Element = class {
  attachShadow({ mode }) { return listen({ mode }); }
};
globalThis.Event = class {};
(0, eval)(linksScript);

const tap = async (attributes, how = {}) => {
  told = [];
  await send(attributes, how);
  return told.join(', ');
};
const send = async (attributes, {
  type = 'click', button = 0, onLink, within, bubbles = true, onTheLink = false,
  trusted = false,
}) => {
  tops = [900, 700, 640];
  const link = listen({
    localName: 'a',
    get href() {
      // An SVG link's is an object.
      if ('xlink:href' in attributes) return { animVal: attributes['xlink:href'] };
      try { return new URL(attributes.href, document.baseURI).href; } catch (_) { return ''; }
    },
    getAttribute: (name) => attributes[name] ?? null,
    getAttributeNS: (_, name) => attributes[`xlink:${name}`] ?? null,
    hasAttribute: (name) => name in attributes,
  });
  if (onLink) link.addEventListener('click', onLink);
  const inner = [...(onTheLink ? [] : [listen({ localName: 'b' })]), link];
  const root = within && new Element().attachShadow({ mode: within });
  const path = [...inner, ...(root ? [root] : []), window];
  let at;
  const event = {
    type, button, bubbles, isTrusted: trusted, eventPhase: 1, defaultPrevented: false, stopped: false,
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
      await l.run(event);
    }
  };
  for (const node of [...path].reverse()) if (!event.stopped) await visit(node, true);
  for (const node of bubbles ? path : path.slice(0, 1)) {
    if (!event.stopped) await visit(node, false);
  }
  event.eventPhase = 0;
  // What is left to the browser would leave the page.
  if (!event.defaultPrevented) told.push('left');
};

const out = {};
const cases = {
  part: [{ href: '#end' }],
  'part, by a finger': [{ href: '#end' }, { trusted: true }],
  'part, for a new window': [{ href: '#end', target: '_blank' }],
  'part, for the frame around': [{ href: '#end', target: '_parent' }],
  'part, for this frame': [{ href: '#end', target: '_SELF' }],
  'part, for this frame by its name': [{ href: '#end', target: 'board' }],
  'part, for no frame': [{ href: '#end', target: '' }],
  'no such part, by a finger': [{ href: '#nowhere' }, { trusted: true }],
  'anchor by name': [{ href: '#old' }],
  encoded: [{ href: '#caf%C3%A9' }],
  'badly encoded': [{ href: '#%E0%A4%A' }],
  top: [{ href: '#' }],
  'no such part': [{ href: '#nowhere' }],
  outside: [{ href: ' https://harbour.example/tides ' }],
  'two slashes': [{ href: '//harbour.example/tides' }],
  'a part, in full': [{ href: 'https://tides.example/boards/today.html#end' }],
  mail: [{ href: 'mailto:harbour@example.test?subject=Tides%20%26%20wind' }],
  drawing: [{ 'xlink:href': 'https://harbour.example/svg' }],
  'a part, in full, in a drawing': [{ 'xlink:href': 'https://tides.example/boards/today.html#end' }],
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
  'kept by cancelBubble': [{ href: '#end' }, { onLink: (e) => { e.cancelBubble = true; } }],
  // The stop a page took from the browser before, which nobody hears of.
  'never ended, then beside a link': [{ href: '#end' }, { onLink: (e) => { e.stopped = true; } }],
  'not bubbling': [{ href: '#end' }, { bubbles: false, onTheLink: true }],
  'not bubbling, inside the link': [{ href: '#end' }, { bubbles: false }],
  'another made while handled': [{ href: '#end' }, {
    onLink: () => send({ href: 'https://harbour.example/tides' }, {}),
  }],
};
(async () => {
  for (const [name, [attributes, how]] of Object.entries(cases)) {
    out[name] = await tap(attributes, how);
    if (name.startsWith('never ended')) out[name] = await tap({});
  }
  console.log(JSON.stringify(out));
})();
