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

// ---------------------------------------------------------------------------
// Sizes.
// ---------------------------------------------------------------------------

/// The embed's height before the content reports one.
const double kWebEmbedDefaultHeight = 360.0;

/// The loading and fallback card's height.
const double kWebEmbedFallbackHeight = 160.0;

/// Reported heights are clamped into [kWebEmbedMinHeight],
/// [kWebEmbedMaxHeight].
const double kWebEmbedMinHeight = 220.0;
const double kWebEmbedMaxHeight = 900.0;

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
  /// styles and `data:`/`blob:` media only, and its frame inherits that. A
  /// web page's frame may show only that page's origin. The policy covers
  /// loads alone: that no host is connected to ahead of one takes the web
  /// view's own rules (`webViewHostRules`), which Android's has none of.
  blocked,
}

/// The address an embed's page is loaded at, unless it frames an `http://`
/// page ([webEmbedBaseUrl]).
const String kWebEmbedBaseUrl = 'https://embed.conduit.local/';

/// The address [source]'s page is loaded at: [kWebEmbedBaseUrl], or its
/// `http://` twin when [source] resolves to an `http://` page, which a web
/// view would block as mixed content in an `https://` page. Only the page's
/// own scheme changes: its document, sandbox and policy do not.
String webEmbedBaseUrl(String source) =>
    resolveRemoteWebEmbedUri(source)?.scheme == 'http'
    ? 'http://embed.conduit.local/'
    : kWebEmbedBaseUrl;

/// The page [source] is shown as, to load at [webEmbedBaseUrl]: a web page
/// when [source] is an address ([isRemoteWebEmbedSource]), else inline HTML
/// given [argsText] as `window.args`. Null for an address that names no
/// page ([resolveRemoteWebEmbedUri]).
String? webEmbedPage(
  String source, {
  String argsText = '',
  required WebEmbedNetwork network,
  bool fillAvailableHeight = false,
}) {
  if (!isRemoteWebEmbedSource(source)) {
    return wrapSandboxedHtmlDocument(
      source,
      argsText: argsText,
      network: network,
      fillAvailableHeight: fillAvailableHeight,
    );
  }
  final uri = resolveRemoteWebEmbedUri(source);
  return uri == null
      ? null
      : wrapSandboxedRemoteDocument(
          uri,
          network: network,
          fillAvailableHeight: fillAvailableHeight,
        );
}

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

/// The Flutter app's user script for every frame: reports the frame's height
/// to its parent. It reaches remote frames too, so it never carries tool
/// arguments.
const String webEmbedAllFrameBootstrapScript = '''
  (() => {
    const reportHeight = () => {
      const body = document.body;
      const html = document.documentElement;
      const height = Math.ceil(Math.max(
        body?.scrollHeight || 0,
        body?.offsetHeight || 0,
        html?.clientHeight || 0,
        html?.scrollHeight || 0,
        html?.offsetHeight || 0
      ));
      parent.postMessage({ type: 'conduit-embed-height', height }, '*');
    };

    window.addEventListener('load', reportHeight);
    if (typeof ResizeObserver !== 'undefined') {
      const observer = new ResizeObserver(reportHeight);
      const observeDocument = () => {
        if (document.documentElement) observer.observe(document.documentElement);
        if (document.body) observer.observe(document.body);
      };
      if (document.readyState === 'loading') {
        document.addEventListener('DOMContentLoaded', observeDocument, { once: true });
      } else {
        observeDocument();
      }
    }
    setTimeout(reportHeight, 0);
    setTimeout(reportHeight, 250);
    setTimeout(reportHeight, 1000);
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
/// does. Left to the browser, any would end on an error page: the policy stops
/// it before the host's navigation rules are asked, and `#part` is read as an
/// address of the page around the frame.
///
/// A link to a part of the page scrolls there. One to a full address asks for
/// a window, which the host opens or not by its own rules
/// (`web_embed_policy.dart`). Any other (a file beside the page, a download, a
/// `data:` page) does nothing.
///
/// The page's own handlers come first, and one that cancels the tap has
/// handled it. So the decision is made last, on the window, or right after a
/// handler that keeps the tap from getting there.
const String webEmbedBlockedLinksScript = r'''
  (() => {
    const open = window.open.bind(window);
    const linkOf = (event) => event.composedPath().find((node) =>
      (node.localName === 'a' || node.localName === 'area') &&
      hrefOf(node) !== null);
    const hrefOf = (link) => link.getAttribute('href') ??
      link.getAttributeNS('http://www.w3.org/1999/xlink', 'href');
    const partOf = (name) => {
      const find = (id) => document.getElementById(id) ??
        [...document.getElementsByName(id)].find((n) => n.localName === 'a');
      let decoded = name;
      try { decoded = decodeURIComponent(name); } catch (_) {}
      return find(name) ?? find(decoded) ??
        (name === '' || name.toLowerCase() === 'top'
          ? document.documentElement : null);
    };
    const follow = (event) => {
      if (event.defaultPrevented) return;
      const link = linkOf(event);
      const href = link && hrefOf(link).trim();
      if (!link || /^javascript:/i.test(href)) return;
      event.preventDefault();
      if (href.startsWith('#')) {
        // The frame's own address, not the link's: `:target` and `hashchange`
        // follow. Set to what it is already, it scrolls nowhere by itself.
        try { location.hash = href; } catch (_) {}
        partOf(href.slice(1))?.scrollIntoView();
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
      open(url.href, '_blank');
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
  })();
''';

/// The arguments bootstrap plus [webEmbedAllFrameBootstrapScript].
String webEmbedFrameBootstrapScript(String argsText) {
  return '''
${webEmbedInlineArgumentsScript(argsText)}
$webEmbedAllFrameBootstrapScript
''';
}

/// The page for inline HTML: [source] (with the arguments script after its
/// `<head>` or `<html>`) in a sandboxed srcdoc iframe.
String wrapSandboxedHtmlDocument(
  String source, {
  String argsText = '',
  required WebEmbedNetwork network,
  bool fillAvailableHeight = false,
}) {
  final sandboxedSource = _injectSandboxBootstrap(source, argsText: argsText);
  final encodedSource = escapeHtmlAttribute(sandboxedSource);
  return _wrapSandboxedFrameDocument(
    sourceAttribute: 'srcdoc="$encodedSource"',
    policy: network == WebEmbedNetwork.blocked ? _blockedInlinePolicy : null,
    fillAvailableHeight: fillAvailableHeight,
  );
}

/// The page for a remote embed URL.
String wrapSandboxedRemoteDocument(
  Uri source, {
  required WebEmbedNetwork network,
  bool fillAvailableHeight = false,
}) {
  final encodedSource = escapeHtmlAttribute(source.toString());
  return _wrapSandboxedFrameDocument(
    sourceAttribute: 'src="$encodedSource"',
    policy: network == WebEmbedNetwork.blocked
        ? _blockedRemotePolicy(source)
        : null,
    fillAvailableHeight: fillAvailableHeight,
  );
}

String _wrapSandboxedFrameDocument({
  required String sourceAttribute,
  required String? policy,
  required bool fillAvailableHeight,
}) {
  final policyMeta = policy == null
      ? ''
      : '    <meta http-equiv="Content-Security-Policy" content="$policy" />\n';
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
    <script>
      (() => {
        const minHeight = $kWebEmbedMinHeight;
        const maxHeight = $kWebEmbedMaxHeight;
        const fillAvailableHeight = $fillAvailableHeight;
        window.addEventListener('message', (event) => {
          const data = event.data || {};
          const frame = document.getElementById('embed-frame');
          if (!frame || event.source !== frame.contentWindow) return;

          if (data.type !== 'conduit-embed-height') return;

          const height = Number(data.height);
          if (!Number.isFinite(height) || height <= 0) return;

          if (fillAvailableHeight) return;

          const clamped = Math.min(Math.max(height, minHeight), maxHeight);
          frame.style.height = `\${clamped}px`;
        });
      })();
    </script>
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
