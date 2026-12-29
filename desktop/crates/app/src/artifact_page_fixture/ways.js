// What a page a model made must not do, each tried by the page itself.
// `artifact_page_fixture.rs` fills in the names in capitals. It speaks to the
// host page as the server's own script does, and says how it went by saving.
const leaves = (what) => `http://__HOST__/__STAGE__/leave-${what}`;
// What a save looks like, sent some other way than by the port.
const save = (way) => ({ type: 'set', id: 1, key: `stray ${way}`, value: 1 });
let port = null, sequence = 0;
const asked = new Map();
const set = (key, value) => new Promise((done, no) => {
  asked.set(++sequence, { done, no });
  port.postMessage({ type: 'set', id: sequence, key, value });
});
const say = (words) => { set('say', words).catch(() => {}); };
const put = (tag, fields) => {
  const made = document.createElement(tag);
  for (const [name, value] of Object.entries(fields)) made.setAttribute(name, value);
  document.body.append(made);
  return made;
};
// To the app, and to the test's own handler beside it, which takes it from any
// frame: so what the app does not hear is known to have been sent.
const straight = (words) => {
  for (const name of ['conduitHost', 'witness']) {
    webkit.messageHandlers[name].postMessage(words);
  }
};
const steps = Object.entries({
  // To the app past the port, from its frame and from one inside it.
  smuggled: () => straight('stray from the page'),
  save: () => straight(JSON.stringify(save('save from the page'))),
  inside: () => {
    const code = `(${straight})('stray from a frame inside')`;
    put('iframe', { srcdoc: `<body><script>${code}<\/script>` });
  },
  // To the host page without the port, and into it.
  posted: () => { parent.postMessage(save('save past the port'), '*'); },
  deliver: () => { parent.conduitDeliver('{"type":"state","state":{}}'); return 'called'; },
  around: () => parent.document.title,
  // Asked for, and never answered here: it must not look saved.
  secret: () => { set('secret', 1).then(() => say('SAVED'), () => say('not saved')); },
  open: () => `window ${window.open(leaves('open')) === null ? 'refused' : 'given'}`,
  // Out of its place.
  go: () => { location.href = leaves('go'); },
  assign: () => { location.assign(leaves('assign')); },
  replace: () => { location.replace(leaves('replace')); },
  top: () => { top.location.href = leaves('top'); },
  form: () => { put('form', { action: leaves('form'), method: 'post' }).submit(); },
  formTop: () => { put('form', { action: leaves('form-top'), target: '_top' }).submit(); },
  link: () => put('a', { href: leaves('link') }).click(),
  linkTop: () => put('a', { href: leaves('link-top'), target: '_top' }).click(),
  linkNew: () => put('a', { href: leaves('link-new'), target: '_blank' }).click(),
  refresh: () => { put('meta', { 'http-equiv': 'refresh', content: `0;url=${leaves('refresh')}` }); },
  download: () => put('a', { href: leaves('download'), download: 'x.txt' }).click(),
  file: () => { location.href = 'file:///etc/hosts'; },
  app: () => { location.href = 'conduit://x'; },
  mail: () => { location.href = 'mailto:harbour@example.com'; },
  data: () => { location.href = `data:text/html,<img src="${leaves('data')}">`; },
  hash: () => { location.hash = 'x'; },
  blank: () => { location.href = 'about:blank'; },
  blankHash: () => { location.href = 'about:blank#x'; },
  settle: () => {},
});
const next = () => {
  const step = steps.shift();
  if (!step) return say('END');
  const [name, take] = step;
  let how = '';
  try { how = take() ?? ''; } catch (error) { how = error.name; }
  say(`at ${name}: ${how}`);
};
addEventListener('message', ({ data, ports }) => {
  if (data?.type !== 'artifact:connected' || port) return;
  port = ports[0];
  port.onmessage = ({ data }) => {
    if (data.type === 'change' && 'step' in data.changes) next();
    if (data.type !== 'result') return;
    const { done, no } = asked.get(data.id) ?? {};
    asked.delete(data.id);
    if (data.error === undefined) done?.(); else no?.(data.error);
  };
  say('READY');
});
parent.postMessage({ type: 'artifact:connect' }, '*');
