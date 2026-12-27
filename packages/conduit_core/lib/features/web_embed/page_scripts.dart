/// The scripts of a page someone else wrote, and what its policy lets run.
///
/// Such a page may run its own scripts: those of its `<script>` elements, which
/// get [kPageScriptNonce] ([pageScriptNoncesScript]), and its handlers
/// (`onclick`). Nothing else counts as a script to it, a `javascript:` address
/// included. The nonce is no secret.
library;

/// The nonce of a page's script elements.
const String kPageScriptNonce = 'conduit';

/// A policy for the scripts of such a page, to stand beside the one that says
/// what it may load, never in its place: a script file with the nonce may come
/// from any host as far as this one goes. All policies of a page count.
/// [hosts] are those its script files may come from without the nonce.
String pageScriptPolicy({Iterable<String> hosts = const []}) {
  final elements = ["'nonce-$kPageScriptNonce'", ...hosts].join(' ');
  return "script-src $elements; script-src-elem $elements; "
      "script-src-attr 'unsafe-inline'";
}

/// Gives every script element of a page the nonce before it runs, whoever wrote
/// it: the page itself, a frame's `srcdoc` in it, or a script of either. For
/// every frame, before the page's own scripts: without it none of them run. It
/// leaves a site shown in a frame alone.
///
/// The page's text stays as written. An engine runs observers before it runs a
/// script element it has read, so one can be marked just in time. While a script
/// runs it doesn't, so what `document.write` is given is marked in its text.
final String pageScriptNoncesScript =
    r'''
(() => {
  if (location.protocol !== 'about:') return;
  const mark = (node) => {
    // The attribute: a clone has no more than that.
    if (node.localName === 'script') node.setAttribute('nonce', '__NONCE__');
  };
  const markIn = (root) => {
    root.querySelectorAll('script').forEach(mark);
    return root;
  };
  const wrap = (owner, name, make) => {
    const own = owner.prototype[name];
    owner.prototype[name] = function (...of) { return make.call(this, own, of); };
  };
  for (const name of ['createElement', 'createElementNS']) {
    wrap(Document, name, function (make, of) {
      const made = make.apply(this, of);
      mark(made);
      return made;
    });
  }
  wrap(Range, 'createContextualFragment', function (make, of) {
    return markIn(make.apply(this, of));
  });
  // What a template holds is in no page that is watched, and runs as soon as it
  // is put into one.
  const template = HTMLTemplateElement.prototype;
  const content = Object.getOwnPropertyDescriptor(template, 'content');
  Object.defineProperty(template, 'content', {
    ...content,
    get() { return markIn(content.get.call(this)); },
  });
  for (const name of ['write', 'writeln']) {
    wrap(Document, name, function (write, of) {
      return write.call(this,
        of.join('').replace(/<script(?=[\s/>])/gi, '$& nonce=__NONCE__ '));
    });
  }
  const watch = (root) => observer.observe(root, {childList: true, subtree: true});
  const observer = new MutationObserver((records) => {
    for (const {addedNodes} of records) {
      for (const node of addedNodes) {
        mark(node);
        if (!node.shadowRoot) continue;
        watch(markIn(node.shadowRoot));
      }
    }
  });
  watch(document);
})();
'''
        .replaceAll('__NONCE__', kPageScriptNonce);

/// A JavaScript function that decides what a tapped link of the page does. It
/// takes one that is given the address a link leads out of the page to, or
/// `null` where only the links to a part of the page are its to decide, and one
/// that gives what an address in the page is relative to, if to anything, and
/// one that says of a tap and its link's address, as written, whether a way out
/// is this function's to decide, or left to the browser, and one that is given
/// the part of the page that a person's tap led to. It gives back one that leads
/// out to an address as a link does.
///
/// A link to a part of the page scrolls there, unless a site's names another
/// window or frame for it, and a `javascript:` one runs as a script of the
/// page. Any other that makes no full address (a file beside the page) or is a
/// download or a `data:` page does nothing.
///
/// The page's own handlers come first, and one that cancels the tap has
/// handled it. So the decision is made last, on the window, or right after a
/// handler that keeps the tap from getting there.
final String pageLinksFunction =
    r'''
(open, base = () => undefined, takes = () => true, reached = () => {}) => {
    const linkOf = (event) => event.composedPath().find((node) =>
      (node.localName === 'a' || node.localName === 'area') &&
      hrefOf(node) !== null);
    const hrefOf = (link) => link.getAttribute('href') ??
      link.getAttributeNS('http://www.w3.org/1999/xlink', 'href');
    const decoded = (text) => {
      try { return decodeURIComponent(text); } catch (_) { return text; }
    };
    const partOf = (name) => {
      const find = (id) => document.getElementById(id) ??
        [...document.getElementsByName(id)].find((n) => n.localName === 'a');
      return find(name) ?? find(decoded(name)) ??
        (name === '' || name.toLowerCase() === 'top'
          ? document.documentElement : null);
    };
    const leadTo = (address) => {
      let url;
      try {
        url = new URL(
          address.startsWith('//') ? `https:${address}` : address, base());
      } catch (_) {
        return;
      }
      if (/^(about|blob|data):$/.test(url.protocol)) return;
      open(url.href);
    };
    // Under a `<base>` that leads elsewhere, `#part` is one of another page. A
    // page without an address has the app's to start with, which is none.
    const start = document.baseURI;
    const page = (address) => address.split('#')[0];
    const based = () => document.querySelector('base[href]') &&
      document.baseURI !== start &&
      page(document.baseURI) !== page(location.href);
    // Whether another window or frame is to show it, which the browser finds.
    // A page without an address can be shown nowhere else.
    const elsewhere = (link) => {
      // An empty one is none to the engines, whatever the standard says.
      const target = link.getAttribute('target') ||
        document.querySelector('base[target]')?.getAttribute('target') || '';
      return /^https?:$/.test(location.protocol) && target !== '' &&
        target !== window.name && !/^_self$/i.test(target) &&
        !(parent === window && /^_(top|parent)$/i.test(target));
    };
    const follow = (event, link) => {
      if (event.defaultPrevented) return;
      const href = hrefOf(link).trim();
      const toPart = href.startsWith('#') && !based() && !elsewhere(link);
      if (!toPart && !(open && takes(event, href))) return;
      event.preventDefault();
      if (toPart) {
        // The frame's own address, not the link's: `:target` and `hashchange`
        // follow. Set to what it is already, it scrolls nowhere by itself.
        try { location.hash = href; } catch (_) {}
        const part = partOf(href.slice(1));
        part?.scrollIntoView();
        if (part && event.isTrusted) reached(part);
        return;
      }
      if (/^javascript:/i.test(href)) {
        const script = document.createElement('script');
        script.nonce = '__NONCE__';
        script.textContent = decoded(href.slice('javascript:'.length));
        document.documentElement.append(script);
        script.remove();
        return;
      }
      if (!link.hasAttribute('download')) leadTo(href);
    };
    // The last tap on a link. One that is over and never came to its end is
    // dropped, but not one whose handler makes this tap.
    let last;
    const first = (event) => {
      if (last && (last.event === event || !last.event.eventPhase)) last.drop();
      if (event.type === 'auxclick' && event.button !== 1) return;
      const link = linkOf(event);
      if (!link) return;
      // One that doesn't bubble follows a link only as its own target.
      if (!event.bubbles && link !== event.composedPath()[0]) return;
      const place = event.bubbles ? window : link;
      let over = false;
      const drop = () => {
        over = true;
        place.removeEventListener(event.type, end);
      };
      const end = (seen) => {
        if (seen !== event || over) return;
        drop();
        follow(event, link);
      };
      place.addEventListener(event.type, end);
      last = { event, drop };
      for (const name of ['stopPropagation', 'stopImmediatePropagation']) {
        const stop = event[name];
        event[name] = () => {
          stop.call(event);
          place.removeEventListener(event.type, end);
          queueMicrotask(() => end(event));
        };
      }
      Object.defineProperty(event, 'cancelBubble', {
        configurable: true,
        get: () => Reflect.get(Event.prototype, 'cancelBubble', event),
        set: (stop) => { if (stop) event.stopPropagation(); },
      });
    };
    const listen = (root) => {
      root.addEventListener('click', first, true);
      root.addEventListener('auxclick', first, true);
    };
    listen(window);
    // A link in a closed shadow tree is seen only from in there.
    const attach = Element.prototype.attachShadow;
    Element.prototype.attachShadow = function (options) {
      const root = attach.call(this, options);
      if (root.mode === 'closed') listen(root);
      return root;
    };
    return leadTo;
}'''
        .replaceFirst('__NONCE__', kPageScriptNonce);
