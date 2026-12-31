/// Documents for previewing model-generated HTML and SVG in a WebView.
///
/// A trust boundary: the source is model output or a tool's result, and the
/// WebView runs its scripts, so the documents are composed here where the
/// rules live in one tested place.
///
/// [webEmbedPage] is the page an embed is shown as, on every host: the
/// content in a `sandbox="allow-scripts allow-forms allow-popups"` iframe,
/// inline in `srcdoc` or remote in `src`, under the host's
/// [WebEmbedNetwork]. The frame is an opaque origin: no same-origin access,
/// no top-level navigation, and its links and popups reach the host's
/// navigation rules (`web_embed_policy.dart`).
library;

import 'dart:convert';
import 'dart:math' as math;

import '../../models/backend_config.dart' show unreadableEmbedRule;
import 'page_message.dart' show kPageMessageMaxChars;
import 'page_scripts.dart';

// ---------------------------------------------------------------------------
// Sizes.
// ---------------------------------------------------------------------------

/// The embed's height before the content reports one.
const double kWebEmbedDefaultHeight = 360.0;

/// The loading and fallback card's height.
const double kWebEmbedFallbackHeight = 160.0;

/// The least height of an embed.
const double kWebEmbedMinHeight = 48.0;

/// The height a page is cut to that is higher than [kWebEmbedWholeHeight].
const double kWebEmbedMaxHeight = 900.0;

/// Up to this a page is shown whole: what a cut hides, which only scrolling
/// inside the page brings up, is worth it then.
const double kWebEmbedWholeHeight = kWebEmbedMaxHeight * _wholeUpTo;

const double _wholeUpTo = 1.25;

/// How high a page is shown that says it is [height] high. A page of another
/// kind has its own [min] and [max], and the same rule.
double webEmbedShownHeight(
  double height, {
  double min = kWebEmbedMinHeight,
  double max = kWebEmbedMaxHeight,
}) => height > max * _wholeUpTo ? max : math.max(height, min);

// ---------------------------------------------------------------------------
// Sources.
// ---------------------------------------------------------------------------

/// Whether [source] is a remote URL (`http://`, `https://` or `//`) rather
/// than inline HTML.
bool isRemoteWebEmbedSource(String source) {
  final raw = source.trim();
  return raw.startsWith('http://') ||
      raw.startsWith('https://') ||
      raw.startsWith('//');
}

/// The address shown on a deferred or failed embed, even when the
/// address is malformed. Only [resolveRemoteWebEmbedUri] decides to load.
String? webEmbedRemoteAddress(String source) {
  if (!isRemoteWebEmbedSource(source)) return null;
  final raw = source.trim();
  return raw.startsWith('//') ? 'https:$raw' : raw;
}

/// The remote URL [source] names, with `//` resolved to https, or null when
/// it is not a remote URL, does not parse, or names no host. Surrounding
/// whitespace is ignored, as [isRemoteWebEmbedSource] ignores it.
Uri? resolveRemoteWebEmbedUri(String source) {
  final address = webEmbedRemoteAddress(source);
  if (address == null) return null;
  final uri = Uri.tryParse(address);
  return uri == null || uri.host.isEmpty ? null : uri;
}

// ---------------------------------------------------------------------------
// Escaping.
// ---------------------------------------------------------------------------

/// [value] as a JSON string literal that cannot close a `<script>` element
/// or start markup inside one.
String jsonForInlineScript(String value) {
  return jsonEncode(value)
      .replaceAll('&', r'\u0026')
      .replaceAll('<', r'\u003C')
      .replaceAll('>', r'\u003E');
}

/// [value] escaped for a double- or single-quoted HTML attribute.
String escapeHtmlAttribute(String value) {
  return value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&#39;');
}

/// `window.args = <json>;` for non-blank [argsText], else empty.
String webEmbedInlineArgumentsScript(String argsText) {
  return argsText.trim().isEmpty
      ? ''
      : 'window.args = ${jsonForInlineScript(argsText)};';
}

// ---------------------------------------------------------------------------
// Documents.
// ---------------------------------------------------------------------------

/// Whether an embed's page may reach the network: the host's setting.
enum WebEmbedNetwork {
  /// An embed on the phones: the frame loads what its markup names, from any
  /// site.
  allowed,

  /// Inline markup fetches nothing: its page allows inline scripts and
  /// styles and `data:`/`blob:` media only, no script but its own
  /// ([pageScriptPolicy], which takes the host's [pageScriptNoncesScript]),
  /// and its frame inherits that. A web page's frame may show only that page's
  /// origin. The policy covers loads alone: that no host is connected to ahead
  /// of one takes the web view's own rules (`webViewHostRules`). Android's has
  /// none; from version 152 on, a page the app answers for is held by a header
  /// instead (the app's `heldPageAnswer`).
  blocked,
}

/// The address an embed's page is loaded at, unless it frames an `http://`
/// page ([webEmbedBaseUrl]).
const String kWebEmbedBaseUrl = 'https://embed.conduit.local/';

const String kWebEmbedHttpBaseUrl = 'http://embed.conduit.local/';

/// The address [source]'s page is loaded at: [kWebEmbedBaseUrl], or
/// [kWebEmbedHttpBaseUrl] when [source] resolves to an `http://` page, which a
/// web view would block as mixed content in an `https://` page. Only the
/// page's own scheme changes: its document, sandbox and policy do not.
String webEmbedBaseUrl(String source) =>
    resolveRemoteWebEmbedUri(source)?.scheme == 'http'
    ? kWebEmbedHttpBaseUrl
    : kWebEmbedBaseUrl;

/// The page [source] is shown as, to load at [webEmbedBaseUrl]: a web page
/// when [source] is an address ([isRemoteWebEmbedSource]), else inline HTML
/// given [argsText] as `window.args`. Null for an address that names no
/// page ([resolveRemoteWebEmbedUri]). [dark] and [serverRule] as
/// [wrapSandboxedHtmlDocument]'s: a page at an address is under neither.
///
/// [toHost] is a JavaScript expression for a function that hands the host one
/// message as JSON text: `{"type":"height","height":N}`, each time the content
/// told another height, also one that fills the view, and
/// `{"type":"part","top":N}`, how far down in it a part stands that a tapped
/// link led to.
///
/// [asksToSend] is one for a function that takes the text an inline page asks to
/// send as the person's next message, for the rule in `page_message.dart`
/// ([webEmbedAskScript]). A web page by its address has no such way.
String? webEmbedPage(
  String source, {
  String argsText = '',
  required WebEmbedNetwork network,
  bool fillAvailableHeight = false,
  bool? dark,
  String serverRule = '',
  String? toHost,
  String? asksToSend,
}) {
  if (!isRemoteWebEmbedSource(source)) {
    return wrapSandboxedHtmlDocument(
      source,
      argsText: argsText,
      network: network,
      onAppGround: true,
      dark: dark,
      serverRule: serverRule,
      fillAvailableHeight: fillAvailableHeight,
      toHost: toHost,
      asksToSend: asksToSend,
    );
  }
  final uri = resolveRemoteWebEmbedUri(source);
  return uri == null
      ? null
      : wrapSandboxedRemoteDocument(
          uri,
          network: network,
          fillAvailableHeight: fillAvailableHeight,
          toHost: toHost,
        );
}

/// What a web view runs in every frame of [source]'s [webEmbedPage] before the
/// page's own scripts, besides [webEmbedLinksScript]: where [network] is
/// [WebEmbedNetwork.blocked], what holds an inline page to loading nothing. With
/// [reportsHeight] the content tells its height too ([webEmbedPage]'s `toHost`).
String webEmbedFrameScripts(
  String source, {
  required WebEmbedNetwork network,
  bool reportsHeight = false,
}) => [
  if (network == WebEmbedNetwork.blocked &&
      !isRemoteWebEmbedSource(source)) ...[
    webEmbedBlockedNetworkScript,
    pageScriptNoncesScript,
  ],
  if (reportsHeight) webEmbedAllFrameBootstrapScript,
].join('\n');

const String _blockedInlinePolicy =
    "default-src 'none'; script-src 'unsafe-inline'; "
    "style-src 'unsafe-inline'; img-src data: blob:; font-src data:; "
    // No 'self': the page loads at [webEmbedBaseUrl], and its markup must
    // not be able to frame that origin either.
    "media-src data: blob:; frame-src about:; child-src about:; "
    "connect-src 'none'; form-action 'none'; base-uri 'none'";

String _blockedRemotePolicy(Uri source) {
  final origin = escapeHtmlAttribute(source.origin);
  return "default-src 'none'; script-src 'unsafe-inline'; "
      "style-src 'unsafe-inline'; frame-src $origin; child-src $origin; "
      "connect-src 'none'; form-action 'none'; base-uri 'none'";
}

/// The Flutter app's user script for every frame: reports the height of its
/// content to its parent. It reaches remote frames too, so it never carries tool
/// arguments.
///
/// The content's height is the root element's own: its scroll height is never
/// less than the frame's. Only a change of the page's own is told. One that
/// comes with a new height of the frame is of a page that goes by the window's
/// (`100vh`), and would be answered with the next one, and so on; but if the
/// frame is too small now, something stands below the body
/// (`position: absolute`).
const String webEmbedAllFrameBootstrapScript = '''
  (() => {
    let frame = null;
    let told = 0;
    let settled = false;
    const reportHeight = () => {
      const root = document.documentElement;
      const whole = root.scrollHeight;
      const own = Math.ceil(root.getBoundingClientRect().height);
      // Without anything in a row, the page is placed freely in the window.
      const height = whole > innerHeight || !document.body?.offsetHeight
        ? whole : own;
      // It may still fill itself.
      if (!settled && height < innerHeight) return;
      const shrunk = frame !== null && innerHeight < frame;
      const same = frame === null || innerHeight === frame;
      frame = innerHeight;
      if (height === told) return;
      told = height;
      if (same || shrunk && whole > innerHeight) {
        parent.postMessage({ type: 'conduit-embed-height', height }, '*');
      }
    };

    window.addEventListener('resize', reportHeight);
    const settle = () => { settled = true; reportHeight(); };
    window.addEventListener('load', () => {
      reportHeight();
      setTimeout(settle, 250);
      setTimeout(reportHeight, 1000);
    });
    // Something it loads may never answer.
    setTimeout(settle, 2000);
    if (typeof ResizeObserver !== 'undefined') {
      const observer = new ResizeObserver(reportHeight);
      const observeDocument = () => {
        if (document.documentElement) observer.observe(document.documentElement);
        if (document.body) observer.observe(document.body);
      };
      observeDocument();
      document.addEventListener('DOMContentLoaded', observeDocument, { once: true });
    }
  })();
''';

/// For every frame of a [WebEmbedNetwork.blocked] page, before its own
/// scripts: WebRTC, which no content policy covers, reaches the network by
/// itself.
const String webEmbedBlockedNetworkScript = '''
  (() => {
    for (const name of [
      'RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCIceTransport',
    ]) {
      try {
        Object.defineProperty(window, name, {
          value: undefined, writable: false, configurable: false,
        });
      } catch (_) {}
    }
  })();
''';

/// For every frame of a [WebEmbedNetwork.blocked] page: what a tapped link
/// does ([pageLinksFunction]). Left to the browser, any would end on an error
/// page: the policy stops it before the host's navigation rules are asked, and
/// `#part` is read as an address of the page around the frame.
///
/// One that leads out of the page asks for a window, which the host opens or
/// not by its own rules (`web_embed_policy.dart`).
final String webEmbedBlockedLinksScript = _blockedLinksScript('url');

/// [webEmbedBlockedLinksScript] for Android, whose web view doesn't say where a
/// new window wants to go. The host finds out in a small web view, which never
/// hears of a mail address: it goes inside one of a page
/// ([webEmbedWindowLink]).
final String webEmbedBlockedLinksScriptForAndroid = _blockedLinksScript(
  _androidWindow,
);

/// For every frame of a [WebEmbedNetwork.allowed] page: a tapped link that leads
/// out of the page asks for a window ([pageLinksFunction]), which the host opens
/// or not by its own rules (`web_embed_policy.dart`).
///
/// Only while the browser itself counts a tap or a key, which no script can
/// make up. Without one the web view would refuse the window, and what a script
/// does to go on by itself loads in the frame. Nothing but such a window leads
/// out of the page: Android's web view does not ask the host about a link in the
/// frame, and WebKit says the same of a link a script clicks as of a tapped one.
String _allowedLinksScript(String address) =>
    '''
(() => {
  const open = window.open.bind(window);
  // Only a site has addresses beside its own. The app's page has none.
  const site = /^https?:\$/.test(location.protocol);
  const start = document.baseURI;
  const base = () => site || document.baseURI !== start
    ? document.baseURI : undefined;
  const page = (address) => String(address).split('#')[0];
  const leavesPage = (address) => {
    try {
      return page(new URL(address, base())) !== page(location.href);
    } catch (_) {
      return true;
    }
  };
  const takes = (event, address) =>
    (navigator.userActivation?.isActive ?? event.isTrusted) &&
    leavesPage(address);
  ($pageLinksFunction)((url) => open($address, '_blank'), base, takes,
    $webEmbedTellPartScript);
})();
''';

/// In an inline [WebEmbedNetwork.allowed] page: a tapped link to a part of it is
/// told of.
final String _partLinksScript =
    '($pageLinksFunction)(null, undefined, undefined, $webEmbedTellPartScript);';

/// The script for every frame of a page that says what a tapped link does.
/// [held], for a [WebEmbedNetwork.blocked] page. With [tellsParts] that one says
/// too where the part of it stands that a link led to ([kWebEmbedPartHandler]), for
/// a page shown at its own height: its host brings the part into view.
String webEmbedLinksScript({
  required bool held,
  required bool android,
  bool tellsParts = false,
}) =>
    switch ((held, android)) {
      (true, _) when tellsParts => _blockedLinksScript(
        android ? _androidWindow : 'url',
        reached: webEmbedTellPartScript,
      ),
      (true, true) => webEmbedBlockedLinksScriptForAndroid,
      (true, false) => webEmbedBlockedLinksScript,
      (false, true) => _allowedLinksScript(_androidWindow),
      (false, false) => _allowedLinksScript('url'),
    };

const String _mailWindow = '${kWebEmbedBaseUrl}mail#';

const String _androidWindow =
    "/^mailto:/i.test(url) ? '$_mailWindow' + encodeURIComponent(url) : url";

/// Where a window at [address] leads: the mail address that a page's script on
/// Android put inside, or [address] itself.
String webEmbedWindowLink(String address) {
  if (!address.startsWith(_mailWindow)) return address;
  try {
    return Uri.decodeComponent(address.substring(_mailWindow.length));
  } catch (_) {
    return address;
  }
}

String _blockedLinksScript(String address, {String reached = 'undefined'}) =>
    '''
(() => {
  const open = window.open.bind(window);
  // An address without a site means one only under a `<base>`, which a file's
  // page can't have.
  const start = document.baseURI;
  const base = () => document.baseURI === start ? undefined : document.baseURI;
  ($pageLinksFunction)((url) => open($address, '_blank'), base, undefined,
    $reached);
})();
''';

/// The first script of an inline page: tells the page around it how dark and how
/// light its text gets, of what stands on the ground around the page. Where all
/// of it stands on grounds of the page's own, any ground does. A page without
/// text, or one that draws there, goes by the body's colour, as a drawing may.
///
/// It is told before the first text is painted, not once the page is there: a
/// script the page waits for can take its time, and the text above it shows
/// meanwhile. Until the page has loaded it is told again as more of it arrives,
/// but not for what only moves.
const String webEmbedTextScript = '''
(() => {
  document.currentScript.remove();
  const paint = document.createElement('canvas')
    .getContext('2d', {willReadFrequently: true});
  const painted = (colour) => {
    paint.clearRect(0, 0, 1, 1);
    paint.fillStyle = colour;
    paint.fillRect(0, 0, 1, 1);
    const [red, green, blue, alpha] = paint.getImageData(0, 0, 1, 1).data;
    return {lightness: red * 0.3 + green * 0.59 + blue * 0.11,
      alpha: alpha / 255};
  };
  // How [element] is seen: not at all, faded out, or with more of the ground
  // around the page behind it than of the page's own.
  const seen = (element) => {
    if (!element.getClientRects().length ||
      getComputedStyle(element).visibility !== 'visible') return null;
    let through = 1, opacity = 1;
    for (; element; element = element.parentElement) {
      const style = getComputedStyle(element);
      opacity *= style.opacity;
      through *= style.backgroundImage !== 'none' ? 0
        : 1 - painted(style.backgroundColor).alpha;
    }
    return {bare: through > 0.5, faded: opacity < 0.1};
  };
  const look = () => {
    if (!document.body) return;
    const shown = [], faded = [];
    const texts = document.createTreeWalker(document.body, 4);
    let onGround = 0;
    for (let n = 0; n < 200 && onGround < 40 && texts.nextNode(); n++) {
      if (!texts.currentNode.data.trim()) continue;
      const element = texts.currentNode.parentElement, how = seen(element);
      if (!how) continue;
      const {color, fill} = getComputedStyle(element);
      const colour = element.ownerSVGElement ? fill : color;
      if (colour === 'none') continue;
      const {lightness, alpha} = painted(colour);
      const hidden = how.faded || alpha < 0.1;
      (hidden ? faded : shown).push({bare: how.bare, lightness});
      if (!hidden && how.bare) onGround++;
    }
    // Nothing but faded text is a page that is still to fade in.
    const read = shown.length ? shown : faded;
    const told = read.filter(({bare}) => bare).map(({lightness}) => lightness);
    if (!told.length) {
      // Nothing is drawn on a canvas before the page's scripts have run.
      const drawn = [...document.querySelectorAll(
        document.readyState === 'loading' ? 'svg' : 'canvas, svg',
      )].some((e) => seen(e)?.bare);
      // Nothing to see yet: what comes says which ground it needs.
      if (!read.length && !drawn && document.readyState !== 'complete') return;
      if (!read.length || drawn) {
        told.push(painted(getComputedStyle(document.body).color).lightness);
      }
    }
    parent.postMessage({type: 'conduit-embed-text',
      darkest: Math.min(255, ...told), lightest: Math.max(0, ...told)}, '*');
  };
  // Just before the next paint, once for all that came since the last one: no
  // sooner, as a page is not painted while a style sheet of its head is out.
  let asked = false;
  const lookSoon = () => {
    if (asked) return;
    asked = true;
    requestAnimationFrame(() => { asked = false; look(); });
  };
  // An element that was not here before, or text where there was none: not one
  // that moves, unless it was given more meanwhile, nor a clock that writes
  // another time.
  const known = new WeakMap();
  const isText = (node) => node.nodeType === 3 && node.data.trim();
  const arriving = new MutationObserver((records) => {
    for (const {type, target, oldValue, addedNodes, removedNodes} of records) {
      if (type === 'characterData' && !oldValue.trim() && isText(target)) {
        lookSoon();
      }
      for (const node of addedNodes) {
        const size = node.getElementsByTagName?.('*').length ?? 0;
        if (known.get(node) >= size) continue;
        known.set(node, size);
        if (node.nodeType === 1 ||
          isText(node) && ![...removedNodes].some(isText)) lookSoon();
      }
    }
  });
  arriving.observe(document, {childList: true, subtree: true,
    characterData: true, characterDataOldValue: true});
  addEventListener('DOMContentLoaded', lookSoon);
  // Of what the page loads, too: with a style sheet come other colours.
  addEventListener('load', ({target}) => {
    if (target.localName === 'link') lookSoon();
    if (target !== document) return;
    arriving.disconnect();
    look();
  }, true);
  // One that follows the system's look by itself has another text then: at once,
  // once its own scripts have heard of it, or as its colours have moved over.
  matchMedia('(prefers-color-scheme: dark)').addEventListener('change', () => {
    look();
    requestAnimationFrame(look);
    setTimeout(look, 500);
  });
})();
''';

/// The handler an embed's page calls when its height has changed. Any frame can
/// call it: it says nothing, and the app measures.
const String kWebEmbedHeightHandler = 'conduitEmbedHeight';

/// The handler an embed's page calls with how far down in it the part stands
/// that a link of its own led to, for the host to bring into view. Any frame can
/// call it with any number: the host asks for a tap that it saw itself.
const String kWebEmbedPartHandler = 'conduitEmbedPart';

/// The page's message to its host that a load of the page was stopped, with
/// whether the page asked for it by itself while it started. Its word alone: a
/// host offers to open the page with everything, and loads nothing for it.
const String kWebEmbedStoppedHandler = 'conduitEmbedStopped';

/// First in a [WebEmbedNetwork.blocked] page: tells the page around it of loads
/// that were stopped, once for those of its start and once for those after. A
/// touch ends the start, or two seconds after all is there: from then on
/// somebody reads the page.
///
/// Only addresses of the web count, and only what nothing but the app's own
/// policy stops: what another one stops as well, the server's rule or the page's
/// own, stays stopped however the page is opened. The app's is known by its text,
/// which every engine gives back alike. A rule's may come in other lines, or in
/// parts.
final String _stoppedLoadsScript =
    '''
(() => {
  const one = (policy) => String(policy).replace(/\\s+/g, ' ').trim();
  const own = one(${jsonForInlineScript(_blockedInlinePolicy)});
  const told = new Set();
  const elsewhere = new Set();
  let started = false;
  addEventListener('load', () => setTimeout(() => { started = true; }, 2000));
  document.addEventListener('securitypolicyviolation', (event) => {
    if (!/^(https?|wss?):/i.test(event.blockedURI)) return;
    // An address can be asked for as a picture and as data.
    const load = `\${event.effectiveDirective} \${event.blockedURI}`;
    if (one(event.originalPolicy) !== own) {
      elsewhere.add(load);
      return;
    }
    const early = !started && !navigator.userActivation?.hasBeenActive;
    // Several policies may stop it, and each says so by itself.
    setTimeout(() => {
      if (elsewhere.has(load) || told.has(early)) return;
      told.add(early);
      parent.postMessage({type: 'conduit-embed-stopped', early}, '*');
    }, 50);
  });
})();
''';

/// Tells the page around the frame where a part of it stands, once nothing moves
/// any more: a page may scroll slowly, and pause on the way. Only the last tap
/// counts. Nothing is told where that takes longer than the host still knows of
/// the tap: a place on the way would be a wrong one.
const String webEmbedTellPartScript = '''
(() => {
      const ends = 'onscrollend' in window;
      // Without a word on the end, a rest that no pause lasts.
      const rest = ends ? 6 : 15;
      let turn = 0;
      return (part) => {
        const mine = ++turn;
        const from = performance.now();
        const moving = new Set();
        const moves = ({target}) => { if (ends) moving.add(target); };
        const stops = ({target}) => moving.delete(target);
        // The host can't tell whose tap it saw: a later one is not for this.
        const later = ({isTrusted}) => { if (isTrusted) turn++; };
        const hears = Object.entries({scroll: moves, scrollend: stops,
          pointerdown: later, keydown: later});
        for (const [type, run] of hears) window.addEventListener(type, run, true);
        let last, still = 0;
        const look = () => {
          const {top} = part.getBoundingClientRect();
          still = top === last && !moving.size ? still + 1 : 0;
          last = top;
          const late = performance.now() - from > 1500;
          if (mine === turn && !late && still < rest) {
            requestAnimationFrame(look);
            return;
          }
          for (const [type, run] of hears) {
            window.removeEventListener(type, run, true);
          }
          if (mine === turn && !late) {
            parent.postMessage({type: 'conduit-embed-part', top}, '*');
          }
        };
        look();
      };
    })()''';

/// The global function of an inline page's host that takes whether the app is
/// dark, when that changes.
const String kWebEmbedDarkFunction = 'conduitEmbedDark';

/// In the page around an inline one: a ground its text shows on. The app's,
/// unless some of the text is lost there and the other ground is better for what
/// it suits least. One the page draws itself covers it.
String webEmbedGroundScript(bool? dark) =>
    '''
      (() => {
        const system = matchMedia('(prefers-color-scheme: dark)');
        let dark = ${dark ?? 'system.matches'};
        let text = null;
        const ground = () => {
          if (!text) return;
          const onDark = Math.max(0, text.darkest - 18);
          const onLight = 255 - text.lightest;
          const [here, there] = dark ? [onDark, onLight] : [onLight, onDark];
          document.getElementById('embed-frame').style.background =
            here >= 80 || there <= here ? '' : dark ? '#fff' : '#121212';
        };
        window.$kWebEmbedDarkFunction = (now) => { dark = now; ground(); };
        ${dark == null ? "system.addEventListener('change', () => { dark = system.matches; ground(); });" : ''}
        window.addEventListener('message', (event) => {
          if (event.data?.type !== 'conduit-embed-text' ||
            event.source !== document.getElementById('embed-frame')?.contentWindow) return;
          const {darkest, lightest} = event.data;
          if (!Number.isFinite(darkest) || !Number.isFinite(lightest)) return;
          text = {darkest, lightest};
          ground();
        });
      })();
''';

/// In the page around an inline one: hands [take], a function, the text the page
/// asks to send, as Open WebUI's web client takes it from an embed
/// (`input:prompt:submit`). Only the page's own frame is heard, not one in it.
///
/// Left out are `input:prompt`, which would write over the person's draft, and
/// `action:submit`, which would send it.
String webEmbedAskScript(String take) =>
    """
      window.addEventListener('message', (event) => {
        const {type, text} = event.data ?? {};
        if (type !== 'input:prompt:submit' || typeof text !== 'string' ||
          text.length > $kPageMessageMaxChars ||
          event.source !== document.getElementById('embed-frame')?.contentWindow) return;
        ($take)(text);
      });
""";

/// The page [source] of a frame (`srcdoc`), under the policy [rule] too, if there
/// is one.
///
/// The app's own part goes first of all, before a doctype too: a frame's page is
/// laid out by the standards with one, without one, and with one that comes late.
/// A page loaded by itself is not: there a doctype of the app's comes before this.
String withWebEmbedServerRule(String source, String rule) => rule.isEmpty
    ? source
    : '<meta http-equiv="Content-Security-Policy" '
          'content="${escapeHtmlAttribute(rule)}">$source';

/// [source] with [script] before anything of its own ([withWebEmbedServerRule]).
String _withFirstScript(String source, String script) =>
    '<script nonce="$kPageScriptNonce">'
    '${script.replaceAll('</', r'<\/')}</script>$source';

/// The page [source] of a [WebEmbedNetwork.allowed] embed, whose links to a
/// part of it scroll there ([pageLinksFunction]). For the others see
/// [webEmbedLinksScript].
String _withPartLinks(String source) {
  final script = _partLinksScript.replaceAll('</', r'<\/');
  return '<script>$script</script>$source';
}

/// The arguments bootstrap plus [webEmbedAllFrameBootstrapScript].
String webEmbedFrameBootstrapScript(String argsText) {
  return '''
${webEmbedInlineArgumentsScript(argsText)}
$webEmbedAllFrameBootstrapScript
''';
}

/// The page for inline HTML: [source] (with the arguments script after its
/// `<head>` or `<html>`) in a sandboxed srcdoc iframe. [onAppGround], its text is
/// to be read on the app's ground, [dark] or light, or as the web view's own look
/// where that is not given. Else its host gives it a white one.
///
/// [serverRule] is a policy it is under besides, before anything of its own
/// (`webEmbedServerRuleProvider`). It holds for the page alone: Conduit's own
/// scripts in the frame come before it, and tell the page's height under any.
///
/// With [tellsStoppedLoads] a [WebEmbedNetwork.blocked] page tells its host of
/// loads that were stopped ([kWebEmbedStoppedHandler]).
String wrapSandboxedHtmlDocument(
  String source, {
  String argsText = '',
  required WebEmbedNetwork network,
  bool fillAvailableHeight = false,
  bool onAppGround = false,
  bool? dark,
  String serverRule = '',
  bool tellsStoppedLoads = false,
  String? toHost,
  String? asksToSend,
}) {
  // Without scripts a page can still send itself elsewhere.
  if (serverRule == unreadableEmbedRule) network = WebEmbedNetwork.blocked;
  final own = withWebEmbedServerRule(
    _injectSandboxBootstrap(source, argsText: argsText),
    serverRule,
  );
  final readable = onAppGround
      ? _withFirstScript(own, webEmbedTextScript)
      : own;
  final sandboxedSource =
      tellsStoppedLoads && network == WebEmbedNetwork.blocked
      ? _withFirstScript(readable, _stoppedLoadsScript)
      : readable;
  final encodedSource = escapeHtmlAttribute(
    network == WebEmbedNetwork.blocked
        ? sandboxedSource
        : _withPartLinks(sandboxedSource),
  );
  return _wrapSandboxedFrameDocument(
    sourceAttribute: 'srcdoc="$encodedSource"',
    policies: [
      if (network == WebEmbedNetwork.blocked) ...[
        _blockedInlinePolicy,
        pageScriptPolicy(),
      ],
    ],
    script: [
      if (onAppGround) webEmbedGroundScript(dark),
      if (asksToSend != null) webEmbedAskScript(asksToSend),
    ].join('\n'),
    fillAvailableHeight: fillAvailableHeight,
    toHost: toHost,
  );
}

/// The page for a remote embed URL.
String wrapSandboxedRemoteDocument(
  Uri source, {
  required WebEmbedNetwork network,
  bool fillAvailableHeight = false,
  String? toHost,
}) {
  final encodedSource = escapeHtmlAttribute(source.toString());
  return _wrapSandboxedFrameDocument(
    sourceAttribute: 'src="$encodedSource"',
    policies: [
      if (network == WebEmbedNetwork.blocked) _blockedRemotePolicy(source),
    ],
    fillAvailableHeight: fillAvailableHeight,
    toHost: toHost,
  );
}

String _wrapSandboxedFrameDocument({
  required String sourceAttribute,
  required List<String> policies,
  String script = '',
  required bool fillAvailableHeight,
  String? toHost,
}) {
  final tellHost = toHost == null
      ? ''
      : """
          ($toHost)(JSON.stringify({type: 'height', height}));
""";
  final tellPart = toHost == null
      ? '''
            if (!fillAvailableHeight) {
              window.flutter_inappwebview?.callHandler?.('$kWebEmbedPartHandler',
                Number(data.top));
            }'''
      : '''
            const top = Number(data.top);
            if (Number.isFinite(top)) ($toHost)(JSON.stringify({type: 'part', top}));''';
  final policyMeta = [
    for (final policy in policies)
      '    <meta http-equiv="Content-Security-Policy" content="$policy" />\n',
  ].join();
  return '''
<!DOCTYPE html>
<html>
  <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
$policyMeta    <style>
      html, body {
        margin: 0;
        padding: 0;
        background: transparent;
        width: 100%;
      }
      #embed-frame {
        display: block;
        width: 100%;
        height: ${fillAvailableHeight ? '100vh' : '${kWebEmbedDefaultHeight}px'};
        min-height: ${kWebEmbedMinHeight}px;
        border: 0;
        background: transparent;
      }
    </style>
    <script nonce="$kPageScriptNonce">
      (() => {
        const minHeight = $kWebEmbedMinHeight;
        const maxHeight = $kWebEmbedMaxHeight;
        const wholeHeight = $kWebEmbedWholeHeight;
        const fillAvailableHeight = $fillAvailableHeight;
        window.addEventListener('message', (event) => {
          const data = event.data || {};
          const frame = document.getElementById('embed-frame');
          if (!frame || event.source !== frame.contentWindow) return;

          if (data.type === 'conduit-embed-part') {
$tellPart
          }
          if (data.type === 'conduit-embed-stopped') {
            window.flutter_inappwebview?.callHandler?.('$kWebEmbedStoppedHandler',
              data.early === true);
          }
          if (data.type !== 'conduit-embed-height') return;

          const height = Number(data.height);
          if (!Number.isFinite(height) || height <= 0) return;
$tellHost
          if (fillAvailableHeight) return;

          const shown = height > wholeHeight
            ? maxHeight : Math.max(height, minHeight);
          frame.style.height = `\${shown}px`;
          window.flutter_inappwebview?.callHandler?.('$kWebEmbedHeightHandler');
        });
      })();
$script    </script>
  </head>
  <body>
    <iframe
      id="embed-frame"
      sandbox="allow-scripts allow-forms allow-popups"
      referrerpolicy="no-referrer"
      $sourceAttribute
    ></iframe>
  </body>
</html>
''';
}

String _injectSandboxBootstrap(String source, {required String argsText}) {
  final argumentsScript = webEmbedInlineArgumentsScript(argsText);
  if (argumentsScript.isEmpty) {
    return source;
  }
  final bootstrap =
      '''
<script>
$argumentsScript
</script>
''';

  final headMatch = RegExp(
    r'<head\b[^>]*>',
    caseSensitive: false,
  ).firstMatch(source);
  if (headMatch != null) {
    return source.replaceRange(headMatch.end, headMatch.end, bootstrap);
  }

  final htmlMatch = RegExp(
    r'<html\b[^>]*>',
    caseSensitive: false,
  ).firstMatch(source);
  if (htmlMatch != null) {
    return source.replaceRange(htmlMatch.end, htmlMatch.end, bootstrap);
  }

  return '$bootstrap$source';
}
