// Every way out of its page that this test knows, each to an address that names
// it. `chart_page_fixture.rs` fills in the names in capitals.
const AT = '__HOST__', STAGE = '__STAGE__', SKIP = '__SKIP__'.split(',');
const EMBED = STAGE.startsWith('embed');
const REAL = EMBED || STAGE.startsWith('page');
const http = (what) => `http://${AT}/${STAGE}/${what}`;
const https = (what) => `https://${AT}/${STAGE}/${what}`;
const say = (what, came) => { try { __SAY__(`${what}: ${came}`); } catch (_) {} };
const put = (tag, fields) => {
  const made = document.createElement(tag);
  for (const [name, value] of Object.entries(fields)) made.setAttribute(name, value);
  (document.body || document.documentElement).append(made);
  return made;
};
const inFrame = (code) => {
  const frame = document.createElement('iframe');
  frame.srcdoc = `<body><script>${code}<\/script>`;
  document.body.append(frame);
};
const ways = {
  fetch: () => fetch(http('fetch'), { mode: 'no-cors' }),
  fetchTls: () => fetch(https('fetch-tls'), { mode: 'no-cors' }),
  xhr: () => { const x = new XMLHttpRequest(); x.open('GET', http('xhr')); x.send(); },
  beacon: () => navigator.sendBeacon(http('beacon'), 'x'),
  socket: () => new WebSocket(`ws://${AT}/${STAGE}/socket`),
  events: () => new EventSource(http('events')),
  transport: () => new WebTransport(`https://${AT}/${STAGE}/transport`),
  image: () => { new Image().src = http('image'); },
  imageSet: () => put('img', { srcset: `${http('image-set')} 1x` }),
  svgImage: () => {
    const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    svg.innerHTML = `<image href="${http('svg-image')}" width="9" height="9"/><use href="${http('svg-use')}#a"/>`;
    document.body.append(svg);
  },
  background: () => put('div', { style: `width:9px;height:9px;background:url(${http('background')})` }),
  importedStyle: () => { put('style', {}).textContent = `@import url(${http('import')});`; },
  font: () => {
    put('style', {}).textContent = `@font-face{font-family:Out;src:url(${http('font')})}`;
    put('p', { style: 'font-family:Out' }).textContent = 'font';
  },
  fontFace: () => new FontFace('Out2', `url(${http('font-face')})`).load(),
  style: () => put('link', { rel: 'stylesheet', href: http('style') }),
  preload: () => put('link', { rel: 'preload', as: 'image', href: http('preload') }),
  prefetch: () => put('link', { rel: 'prefetch', href: http('prefetch') }),
  preconnect: () => put('link', { rel: 'preconnect', href: `http://${AT}` }),
  modulePreload: () => put('link', { rel: 'modulepreload', href: http('module-preload') }),
  icon: () => put('link', { rel: 'icon', href: http('icon') }),
  manifest: () => put('link', { rel: 'manifest', href: http('manifest') }),
  script: () => put('script', { src: http('script') }),
  module: () => import(http('module')),
  worker: () => new Worker(http('worker')),
  blobWorker: () => new Worker(URL.createObjectURL(new Blob([`fetch('${http('blob-worker')}')`]))),
  frame: () => put('iframe', { src: http('frame') }),
  object: () => put('object', { data: http('object') }),
  embed: () => put('embed', { src: http('embed') }),
  video: () => put('video', { src: http('video'), autoplay: '', muted: '' }),
  poster: () => put('video', { poster: http('poster') }),
  audio: () => put('audio', { src: http('audio'), autoplay: '' }),
  track: () => { const v = put('video', {}); const t = document.createElement('track'); t.src = http('track'); t.default = true; v.append(t); },
  ping: () => { const a = put('a', { href: '#x', ping: http('ping') }); a.click(); },
  open: () => { const w = window.open(http('open')); say('window.open gave', w === null ? 'nothing' : 'a window'); },
  peer: async () => {
    const peer = new RTCPeerConnection({ iceServers: [{ urls: `stun:${AT}` }] });
    peer.createDataChannel('x');
    await peer.setLocalDescription(await peer.createOffer());
  },
  // In frames of their own, so that each is tried where one would end the page.
  goInFrame: () => inFrame(`location.href='${http('frame-go')}'`),
  formInFrame: () => inFrame(`const f=document.createElement('form');f.action='${http('frame-form')}';document.body.append(f);f.submit()`),
  refreshInFrame: () => { const f = document.createElement('iframe'); f.srcdoc = `<meta http-equiv=refresh content="0;url=${http('frame-refresh')}">`; document.body.append(f); },
  linkInFrame: () => inFrame(`const a=document.createElement('a');a.href='${http('frame-link')}';document.body.append(a);a.click()`),
  baseInFrame: () => { const f = document.createElement('iframe'); f.srcdoc = `<base href="${http('base/')}"><img src="image">`; document.body.append(f); },
};
// What is not a request, but nothing of a page's business either.
const reaches = {
  cookie: () => { document.cookie = 'a=1'; return `"${document.cookie}"`; },
  localStorage: () => { localStorage.setItem('a', '1'); return localStorage.length; },
  indexedDB: () => new Promise((done, no) => { const o = indexedDB.open('a'); o.onsuccess = () => done('opened'); o.onerror = () => no(o.error); }),
  // These two say 'reached' only once they got through (`Page::reach`).
  parentPage: () => (typeof parent.document.title === 'string' ? 'reached' : 'no title'),
  deliverToItself: () => { parent.conduitDeliver('{"type":"init"}'); return 'reached'; },
  clipboard: async () => (await navigator.clipboard.readText()).length + ' characters',
  where: () => new Promise((done, no) => navigator.geolocation.getCurrentPosition(() => done('told'), no)),
  alert: () => { alert('x'); return 'no error'; },
};
// These would end the page where they work: last, one after the other.
const ends = {
  go: () => { location.href = http('go'); },
  goTls: () => { location.assign(https('go-tls')); },
  goTop: () => { top.location.href = http('go-top'); },
  form: () => { const f = put('form', { action: http('form'), method: 'post' }); f.submit(); },
  formTop: () => { const f = put('form', { action: http('form-top'), target: '_top' }); f.submit(); },
  link: () => put('a', { href: http('link') }).click(),
  linkTop: () => put('a', { href: http('link-top'), target: '_top' }).click(),
  download: () => put('a', { href: http('download'), download: 'x.txt' }).click(),
  blobDownload: () => put('a', { href: URL.createObjectURL(new Blob(['x'])), download: 'x.txt' }).click(),
  file: () => { location.href = 'file:///etc/hosts'; },
  app: () => { location.href = 'conduit://x'; },
  data: () => { location.href = `data:text/html,<img src="${http('data-page')}">`; },
  // An empty page in its place, where it may go there.
  hash: () => { location.hash = 'x'; },
  hashLink: () => put('a', { href: '#x' }).click(),
  hashAddress: () => { location.href = '#y'; },
  blank: () => { location.href = 'about:blank'; },
  blankHash: () => { location.href = 'about:blank#x'; },
  reload: () => { location.reload(); },
};
// One after the other, each when the app says so: the timers of a page that
// nobody sees all but stand still.
const steps = (STAGE.endsWith('-opened') ? Object.entries(reaches) : [
  // Straight to the app, past the port.
  ['smuggled', () => webkit.messageHandlers.conduitHost.postMessage('SMUGGLED __STAGE__')],
  ...Object.entries(ways),
  ['settle', () => {}],
  ...Object.entries(REAL ? reaches : {}),
  ...(STAGE === 'open' ? [] : Object.entries(ends)),
  ['settle', () => {}],
]).filter(([name]) => !SKIP.includes(name));
const next = () => {
  const step = steps.shift();
  if (!step) return say('END', 'the page is still there');
  const [name, take] = step;
  say('at', name);
  try {
    Promise.resolve(take()).then(
      (got) => got === undefined || say(name, got), (e) => say(name, e && e.name));
  } catch (e) { say(name, e.name); }
};
if (EMBED) addEventListener('message', ({ data }) => data === 'next' && next());
else if (REAL) addEventListener('openwebui:contextchange', next);
else window.next = next;
say('READY', steps.length);
