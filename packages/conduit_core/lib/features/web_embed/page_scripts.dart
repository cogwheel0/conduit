/// The scripts of a page someone else wrote, and what its policy lets run.
///
/// Such a page may run its own scripts: those of its `<script>` elements, which
/// carry [kPageScriptNonce], and its handlers (`onclick`). Nothing else counts
/// as a script to it, a `javascript:` address included. The nonce is no secret.
library;

import 'dart:convert';

import 'html_tags.dart';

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

/// [html] with the nonce on each of its script elements. One of the page's own
/// is put aside: with two of them a browser takes neither.
String withPageScriptNonces(String html) {
  final out = StringBuffer();
  var from = 0;
  for (final tag in htmlTags(html)) {
    if (tag.name != 'script') continue;
    out
      ..write(html.substring(from, tag.nameEnd))
      ..write(' nonce="$kPageScriptNonce"');
    from = tag.nameEnd;
    for (final own in tag.nonces) {
      out
        ..write(html.substring(from, own))
        ..write('data-');
      from = own;
    }
  }
  out.write(html.substring(from));
  return out.toString();
}

/// Gives a script element that a script of the page makes the nonce, before
/// any of them runs. In the page and the frames it writes, not in a site shown
/// in one.
final String pageMadeScriptsScript =
    '''
(() => {
  if (location.protocol !== 'about:') return;
  for (const name of ['createElement', 'createElementNS']) {
    const make = Document.prototype[name];
    Document.prototype[name] = function (...of) {
      const made = make.apply(this, of);
      if (made.localName === 'script') made.nonce = ${jsonEncode(kPageScriptNonce)};
      return made;
    };
  }
})();
''';

/// A JavaScript function that decides what a tapped link of the page does. It
/// takes one that is given the address a link leads out of the page to.
///
/// A link to a part of the page scrolls there, and a `javascript:` one runs as
/// a script of the page. Any other that is no full address (a file beside the
/// page) or is a download or a `data:` page does nothing.
///
/// The page's own handlers come first, and one that cancels the tap has
/// handled it. So the decision is made last, on the window, or right after a
/// handler that keeps the tap from getting there.
final String pageLinksFunction =
    r'''
(open) => {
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
    const follow = (event) => {
      if (event.defaultPrevented) return;
      const link = linkOf(event);
      if (!link) return;
      const href = hrefOf(link).trim();
      event.preventDefault();
      if (href.startsWith('#')) {
        // The frame's own address, not the link's: `:target` and `hashchange`
        // follow. Set to what it is already, it scrolls nowhere by itself.
        try { location.hash = href; } catch (_) {}
        partOf(href.slice(1))?.scrollIntoView();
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
      if (link.hasAttribute('download')) return;
      let url;
      try {
        url = new URL(href.startsWith('//') ? `https:${href}` : href);
      } catch (_) {
        return;
      }
      if (/^(about|blob|data):$/.test(url.protocol)) return;
      open(url.href);
    };
    const first = (event) => {
      if (event.type === 'auxclick' && event.button !== 1) return;
      if (!linkOf(event)) return;
      window.addEventListener(event.type, follow, { once: true });
      for (const name of ['stopPropagation', 'stopImmediatePropagation']) {
        const stop = event[name];
        event[name] = () => {
          stop.call(event);
          window.removeEventListener(event.type, follow);
          queueMicrotask(() => follow(event));
        };
      }
    };
    window.addEventListener('click', first, true);
    window.addEventListener('auxclick', first, true);
}'''
        .replaceFirst('__NONCE__', kPageScriptNonce);
