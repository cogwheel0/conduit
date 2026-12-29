/// The pages a visualization is drawn in, and the messages that pass between
/// them and the host, as Open WebUI 0.14.0's web client builds its frame
/// (`frame.ts`, `runtime.ts`).
///
/// A trust boundary. The model's HTML runs only in the frame: a
/// `sandbox="allow-scripts"` iframe (an opaque origin, so no storage,
/// cookies, forms, popups or navigation) under [kVisualizationFramePolicy]
/// (no loads from the network, no frames; the host adds what a policy does not
/// cover, see `webViewHostRules`). It reaches nothing but a message port to the
/// host page around it, which relays the port to the host's native bridge
/// as JSON text. The libraries come over that port as script text, so the
/// frame never fetches.
library;

import 'dart:convert';

import 'package:meta/meta.dart';

import '../web_embed/page_message.dart' show kPageMessageMaxChars;
import '../web_embed/page_scripts.dart' show kPageScriptNonce, pageScriptPolicy;
import '../web_embed/web_embed_document.dart'
    show escapeHtmlAttribute, withWebEmbedServerRule;

/// The frame's content security policy (`VISUALIZATION_CSP`). Beside it stands
/// [pageScriptPolicy]: only its script elements run, not every inline script.
const String kVisualizationFramePolicy =
    "default-src 'none'; script-src 'unsafe-inline'; script-src-attr 'none'; "
    "style-src 'unsafe-inline'; img-src data: blob:; connect-src 'none'; "
    "font-src 'none'; media-src 'none'; frame-src 'none'; "
    "object-src 'none'; worker-src 'none'; base-uri 'none'; "
    "form-action 'none'";

/// The host page's policy. A srcdoc frame inherits it on top of its own, so
/// it allows what the frame needs and, besides, only the frame itself.
const String _hostPolicy =
    "default-src 'none'; script-src 'unsafe-inline'; "
    "style-src 'unsafe-inline'; img-src data: blob:; frame-src about:; "
    "child-src about:; connect-src 'none'; font-src 'none'; "
    "media-src 'none'; object-src 'none'; worker-src 'none'; "
    "base-uri 'none'; form-action 'none'";

/// The most JSON text one message from the frame may be: a sendMessage
/// request's text (16,000 characters) with room for escaping.
const int kVisualizationMaxMessageChars = 128 * 1024;

/// The most of a failure's words the frame hands on, in UTF-16 units.
const int kVisualizationMaxErrorChars = 500;

const String _frameStyles =
    ':root{color-scheme:light;--owui-background:#fff;--owui-surface:#f5f5f5;'
    '--owui-text:#171717;--owui-muted:#737373;--owui-border:#e5e5e5;'
    '--owui-accent:#2563eb;font:calc(1rem * var(--owui-text-scale,1))/1.4 '
    'system-ui,sans-serif;color:var(--owui-text);'
    'background:var(--owui-background)}'
    ':root[data-theme=dark]{color-scheme:dark;--owui-background:#171717;'
    '--owui-surface:#262626;--owui-text:#f5f5f5;--owui-muted:#a3a3a3;'
    '--owui-border:#404040;--owui-accent:#60a5fa}'
    '*{box-sizing:border-box}h1,h2,h3,h4,h5,h6,strong,b,th{font-weight:500}'
    'h1,h2,h3,h4,h5,h6,p,ul,ol,figure{margin:0.25rem 0}'
    'ul,ol{padding-inline-start:1.25rem}'
    'body{margin:0;padding:0;font-size:0.90625rem}'
    '#visualization-root{display:flow-root;min-width:0}'
    'svg{max-width:100%;height:auto}'
    'button,input,select,textarea{font:inherit;color:inherit}'
    'button,input,select,textarea,summary{accent-color:var(--owui-accent)}'
    'button,input,select,textarea{border:0.0625rem solid var(--owui-border);'
    'border-radius:0.375rem;padding:0.1875rem 0.375rem;'
    'background:var(--owui-surface)}'
    'button,summary{cursor:pointer}button:hover{filter:brightness(.95)}'
    'label{display:block;margin:0.25rem 0}input[type=range]{width:100%;padding:0}'
    'table{border-collapse:collapse;width:100%}'
    'th,td{text-align:start;border-bottom:0.0625rem solid var(--owui-border);'
    'padding:0.25rem 0.375rem}details{padding:0.25rem 0}'
    ':focus-visible{outline:0.125rem solid var(--owui-accent);'
    'outline-offset:0.1875rem}'
    '.chart-container{position:relative;width:100%;min-width:0;height:15rem}'
    ':root[data-reduced-motion=true] *{animation:none!important;'
    'transition:none!important}';

/// The frame's own script: Open WebUI's `visualizationRuntime`, given
/// preview HTML already cut ([visualizationPreviewHtml]) and the host's
/// colours with its context.
final String _frameRuntime =
    r'''
(() => {
  'use strict';
  const root = document.getElementById('visualization-root');
  const colorNames = ['background', 'surface', 'text', 'muted', 'border', 'accent'];
  const colorPattern = /^#[0-9a-f]{6}(?:[0-9a-f]{2})?$/i;
  let port;
  let initialized = false, initializing = false, prepared = false;
  let heightFrame = 0, lastHeight = 0, requestSequence = 0;
  const requests = new Map();
  const send = (data) => { if (port) port.postMessage(data); };
  const fail = (message) => send({ type: 'error', message: String(message).slice(0, __MAX_ERROR__) });

  function appendScript(source, placeholder) {
    const script = document.createElement('script');
    script.nonce = '__NONCE__';
    script.textContent = source;
    if (placeholder) placeholder.replaceWith(script);
    else document.head.append(script);
  }

  function applyColors(colors) {
    if (!colors || typeof colors !== 'object') return;
    for (const name of colorNames) {
      const value = colors[name];
      if (typeof value === 'string' && colorPattern.test(value)) {
        document.documentElement.style.setProperty('--owui-' + name, value);
      }
    }
  }

  // Chart.js copies scale defaults at construction; callbacks keep those copies theme-aware.
  const themeColor = (name) => () =>
    getComputedStyle(document.documentElement).getPropertyValue('--owui-' + name).trim();
  const mutedColor = themeColor('muted'), borderColor = themeColor('border');

  // Colours for the datasets that name none, those of Chart.js's own Colors plugin.
  // That one steps back where the defaults are the theme's, and for a whole chart
  // once any of its datasets names a colour.
  function colorCharts(Chart) {
    const defaults = Chart.defaults;
    defaults.color = mutedColor;
    defaults.borderColor = defaults.backgroundColor = borderColor;
    const standing = () => [defaults, ...['arc', 'bar', 'line', 'point'].map((name) => defaults.elements[name])]
      .flatMap((options) => [options.borderColor, options.backgroundColor]);
    const ours = standing();
    const palette = ['54, 162, 235', '255, 99, 132', '255, 159, 64', '255, 205, 86',
      '75, 192, 192', '153, 102, 255', '201, 203, 207'];
    const color = (index, alpha) => 'rgba(' + palette[index % palette.length] + ', ' + alpha + ')';
    const named = (options) => Boolean(options && (options.borderColor || options.backgroundColor));
    const anyNamed = (group) => Object.values(group || {}).some(named);
    Chart.register({
      id: 'datasetColors',
      beforeLayout(chart) {
        const options = chart.config.options || {};
        if (named(options) || anyNamed(options.elements) || anyNamed(options.datasets) ||
            anyNamed(defaults.datasets) || standing().some((color, index) => color !== ours[index])) return;
        chart.data.datasets.forEach((dataset, index) => {
          if (named(dataset)) return;
          const type = chart.getDatasetMeta(index).type;
          if (type === 'pie' || type === 'doughnut' || type === 'polarArea') {
            dataset.backgroundColor = ({ dataIndex }) => color(dataIndex || 0, type === 'polarArea' ? 0.5 : 1);
          } else {
            dataset.borderColor = color(index, 1);
            dataset.backgroundColor = color(index, 0.5);
          }
        });
      }
    });
  }

  function contextChanged(context, colors) {
    window.openwebui.context = Object.freeze({ ...context });
    const html = document.documentElement;
    html.dataset.theme = context.theme;
    html.style.setProperty('--owui-text-scale', context.textScale);
    html.lang = context.language;
    html.dir = context.direction;
    html.dataset.reducedMotion = String(context.reducedMotion);
    applyColors(colors);
    for (const chart of Object.values(window.Chart?.instances || {})) chart.update('none');
    window.dispatchEvent(new CustomEvent('openwebui:contextchange', { detail: window.openwebui.context }));
  }

  window.openwebui = {
    context: { theme: 'light', language: 'en', direction: 'ltr', reducedMotion: false, textScale: '1' },
    sendMessage(text) {
      if (!initialized || requests.size || typeof text !== 'string' || !text.trim() || text.length > 16000) {
        return Promise.resolve({ sent: false });
      }
      const requestId = String(++requestSequence);
      return new Promise((resolve) => {
        requests.set(requestId, resolve);
        send({ type: 'send-message', requestId, text });
      });
    }
  };

  function scheduleHeight() {
    if (heightFrame) return;
    heightFrame = requestAnimationFrame(() => {
      heightFrame = 0;
      let bottom = Math.max(root.getBoundingClientRect().bottom, root.scrollHeight);
      for (const svg of root.querySelectorAll('svg')) {
        try {
          const box = svg.getBBox();
          const matrix = svg.getScreenCTM();
          if (matrix) {
            bottom = Math.max(bottom, new DOMPoint(box.x + box.width, box.y + box.height).matrixTransform(matrix).y);
          }
        } catch (_) {
          // Hidden SVGs have no bounding box.
        }
      }
      const height = Math.ceil(bottom + window.scrollY);
      if (height !== lastHeight && Number.isFinite(height)) {
        lastHeight = height;
        send({ type: 'height', value: height });
      }
    });
  }

  function prepare(source, final) {
    const doc = new DOMParser().parseFromString(source, 'text/html');
    const scripts = [];
    // Only placeholders created here may select executable source.
    for (const node of doc.querySelectorAll('[data-owui-script]')) node.removeAttribute('data-owui-script');
    for (const script of doc.querySelectorAll('script')) {
      if (final) {
        const type = (script.getAttribute('type') || '').trim().toLowerCase();
        if (script.hasAttribute('src') || script.hasAttribute('href') || script.hasAttribute('xlink:href') ||
            !['', 'text/javascript', 'application/javascript'].includes(type)) {
          throw new Error('Use classic inline scripts and bundled libraries only.');
        }
        const placeholder = doc.createElement('template');
        placeholder.dataset.owuiScript = String(scripts.length);
        scripts.push(script.textContent || '');
        script.replaceWith(placeholder);
      } else {
        script.remove();
      }
    }
    const head = Array.from(doc.head.querySelectorAll('style, template[data-owui-script]'), (node) => node.outerHTML).join('');
    const fragment = window.DOMPurify.sanitize(head + doc.body.innerHTML, {
      RETURN_DOM_FRAGMENT: true,
      SANITIZE_DOM: false,
      FORCE_BODY: true,
      USE_PROFILES: { html: true, svg: true, svgFilters: true },
      ADD_TAGS: ['style'],
      FORBID_TAGS: ['script', 'iframe', 'object', 'embed', 'base', 'meta', 'link', 'form', 'foreignObject'],
      FORBID_ATTR: ['srcdoc', 'autofocus', 'target', 'download']
    });
    // Navigation is not a capability of the generated fragment.
    for (const anchor of fragment.querySelectorAll('a')) {
      anchor.removeAttribute('href');
      anchor.removeAttribute('xlink:href');
    }
    return { fragment, scripts };
  }

  function reconcile(existing, incoming) {
    const wanted = Array.from(incoming.childNodes);
    for (let index = 0; index < wanted.length; index++) {
      const next = wanted[index];
      const old = existing.childNodes[index];
      if (!old) {
        existing.appendChild(next.cloneNode(true));
        continue;
      }
      if (old.nodeType !== next.nodeType || old.nodeName !== next.nodeName ||
          (old instanceof Element && next instanceof Element &&
            (old.namespaceURI !== next.namespaceURI || old.id !== next.id))) {
        existing.replaceChild(next.cloneNode(true), old);
        continue;
      }
      if (old.nodeType === Node.TEXT_NODE || old.nodeType === Node.COMMENT_NODE) {
        if (old.nodeValue !== next.nodeValue) old.nodeValue = next.nodeValue;
      } else if (old instanceof Element && next instanceof Element) {
        for (const attr of Array.from(old.attributes)) {
          if (!next.hasAttributeNS(attr.namespaceURI, attr.localName)) old.removeAttributeNS(attr.namespaceURI, attr.localName);
        }
        for (const attr of Array.from(next.attributes)) {
          if (old.getAttributeNS(attr.namespaceURI, attr.localName) !== attr.value) {
            old.setAttributeNS(attr.namespaceURI, attr.name, attr.value);
          }
        }
        reconcile(old, next);
        // A template's children live in its content, not its childNodes.
        if (old instanceof HTMLTemplateElement && next instanceof HTMLTemplateElement) {
          reconcile(old.content, next.content);
        }
      }
    }
    while (existing.childNodes.length > wanted.length) existing.lastChild.remove();
  }

  function receive(event) {
    const data = event.data;
    try {
      if (data && data.type === 'init' && !prepared) {
        appendScript(data.purifierSource);
        if (!window.DOMPurify) throw new Error('Visualization sanitizer could not load.');
        prepared = true;
        contextChanged(data.context, data.colors);
        send({ type: 'ready' });
      } else if (data && data.type === 'context' && prepared) {
        contextChanged(data.context, data.colors);
      } else if (data && data.type === 'preview' && prepared && !initialized && !initializing) {
        reconcile(root, prepare(data.html, false).fragment);
        scheduleHeight();
      } else if (data && data.type === 'finalize' && prepared && !initialized && !initializing) {
        initializing = true;
        const { fragment, scripts } = prepare(data.html, true);
        reconcile(root, fragment);
        if (data.chartSource) {
          appendScript(data.chartSource);
          if (!window.Chart) throw new Error('Chart.js could not load.');
          colorCharts(window.Chart);
        }
        // Set before running user code so its callbacks can use the bridge.
        initialized = true;
        root.inert = false;
        for (const placeholder of root.querySelectorAll('template[data-owui-script]')) {
          appendScript(scripts[Number(placeholder.dataset.owuiScript)], placeholder);
        }
        initializing = false;
        send({ type: 'initialized' });
        scheduleHeight();
      } else if (data && data.type === 'send-message-result') {
        const resolve = requests.get(data.requestId);
        requests.delete(data.requestId);
        if (resolve) resolve({ sent: data.sent === true });
      }
    } catch (error) {
      initializing = false;
      fail(error instanceof Error ? error.message : 'Visualization failed.');
    }
  }

  function connect(event) {
    if (event.source !== parent || !event.data || event.data.type !== 'visualization:connect' || !event.ports[0] || port) return;
    port = event.ports[0];
    port.onmessage = receive;
    window.removeEventListener('message', connect);
  }
  window.addEventListener('message', connect);
  window.addEventListener('error', (event) => fail(event.message));
  window.addEventListener('unhandledrejection', (event) => fail(String(event.reason)));
  new ResizeObserver(scheduleHeight).observe(root);
  document.addEventListener('toggle', scheduleHeight, true);
  window.addEventListener('resize', scheduleHeight);
  parent.postMessage({ type: 'visualization:connect-ready' }, '*');
})();
'''
        .replaceFirst('__NONCE__', kPageScriptNonce)
        .replaceFirst('__MAX_ERROR__', '$kVisualizationMaxErrorChars');

/// The frame's document: the policy, the styles and the runtime, with no
/// content. Content arrives over the port. All of it is under [serverRule] too,
/// as in Open WebUI (`webEmbedServerRuleProvider`).
String visualizationFrameDocument({String serverRule = ''}) =>
    withWebEmbedServerRule(_visualizationFrameDocument, serverRule);

final String _visualizationFrameDocument =
    '<!doctype html><html><head><meta charset="utf-8">'
    '<meta http-equiv="Content-Security-Policy" '
    'content="$kVisualizationFramePolicy">'
    '<meta http-equiv="Content-Security-Policy" '
    'content="${pageScriptPolicy()}">'
    '<meta name="viewport" content="width=device-width, initial-scale=1">'
    '<style>$_frameStyles</style></head>'
    '<body><main id="visualization-root" inert></main>'
    '<script nonce="$kPageScriptNonce">$_frameRuntime</script></body></html>';

/// The page a host loads in its web view: [visualizationFrameDocument] in a
/// sandboxed frame named [title], and a relay between the frame's port and
/// the host.
///
/// [bridge] is a JavaScript expression for a function that hands the host
/// one message as JSON text (the host's native bridge). The host sends a
/// message the other way by calling the global function [deliverName] with
/// its JSON text ([VisualizationHostMessage]). The relay starts the host's
/// side with `{"type": "connected"}` once the frame is listening.
String visualizationHostPage({
  required String title,
  required String bridge,
  required String deliverName,
  String serverRule = '',
}) {
  final frame = escapeHtmlAttribute(
    visualizationFrameDocument(serverRule: serverRule),
  );
  final script =
      '''
(() => {
  'use strict';
  const toHost = $bridge;
  let port = null;
  window.addEventListener('message', (event) => {
    const frame = document.getElementById('visualization-frame');
    if (port || !frame || event.source !== frame.contentWindow || !event.data ||
        event.data.type !== 'visualization:connect-ready') return;
    const channel = new MessageChannel();
    port = channel.port1;
    port.onmessage = (message) => {
      let payload;
      try { payload = JSON.stringify(message.data); } catch (_) { return; }
      if (typeof payload === 'string' && payload.length <= $kVisualizationMaxMessageChars) toHost(payload);
    };
    frame.contentWindow.postMessage({ type: 'visualization:connect' }, '*', [channel.port2]);
    toHost(JSON.stringify({ type: 'connected' }));
  });
  Object.defineProperty(window, ${jsonEncode(deliverName)}, {
    value: (payload) => {
      if (!port || typeof payload !== 'string') return;
      let data;
      try { data = JSON.parse(payload); } catch (_) { return; }
      port.postMessage(data);
    },
    writable: false,
    configurable: false
  });
})();
''';
  return '<!doctype html><html><head><meta charset="utf-8">'
      '<meta http-equiv="Content-Security-Policy" content="$_hostPolicy">'
      '<meta http-equiv="Content-Security-Policy" '
      'content="${pageScriptPolicy()}">'
      '<meta name="viewport" content="width=device-width, initial-scale=1">'
      '<style>html,body{margin:0;padding:0;height:100%;overflow:hidden;'
      'background:transparent}#visualization-frame{display:block;'
      'width:100%;height:100%;border:0;background:transparent}</style>'
      '<script nonce="$kPageScriptNonce">'
      '${script.replaceAll('</', r'<\/')}</script></head>'
      '<body><iframe id="visualization-frame" sandbox="allow-scripts" '
      'referrerpolicy="no-referrer" title="${escapeHtmlAttribute(title)}" '
      'srcdoc="$frame"></iframe></body></html>';
}

// ---------------------------------------------------------------------------
// Messages from the frame.
// ---------------------------------------------------------------------------

/// A message the host page relays from the frame, checked
/// ([VisualizationFrameMessage.parse]).
@immutable
sealed class VisualizationFrameMessage {
  const VisualizationFrameMessage();

  /// [payload] as one of the messages the frame sends, or null for anything
  /// else: not JSON, not an object, an unknown type, a field of the wrong
  /// kind, or past [kVisualizationMaxMessageChars].
  static VisualizationFrameMessage? parse(String payload) {
    if (payload.length > kVisualizationMaxMessageChars) return null;
    final Object? data;
    try {
      data = jsonDecode(payload);
    } on FormatException {
      return null;
    }
    if (data is! Map) return null;
    switch (data['type']) {
      case 'connected':
        return const VisualizationConnected();
      case 'ready':
        return const VisualizationReady();
      case 'initialized':
        return const VisualizationInitialized();
      case 'height':
        final value = data['value'];
        return value is num && value.isFinite && value >= 0
            ? VisualizationHeight(value.toDouble())
            : null;
      case 'error':
        final message = data['message'];
        if (message is! String) return null;
        return VisualizationError(
          message.length > kVisualizationMaxErrorChars
              ? message.substring(0, kVisualizationMaxErrorChars)
              : message,
        );
      case 'send-message':
        final requestId = data['requestId'];
        final text = data['text'];
        if (requestId is! String || requestId.length > 80) return null;
        return VisualizationSendMessage(
          requestId: requestId,
          text:
              text is String &&
                  text.trim().isNotEmpty &&
                  text.length <= kPageMessageMaxChars
              ? text
              : null,
        );
    }
    return null;
  }
}

/// The frame is listening: send it [VisualizationHostMessage.init].
final class VisualizationConnected extends VisualizationFrameMessage {
  const VisualizationConnected();
}

/// The frame has its sanitizer and context: send it the content.
final class VisualizationReady extends VisualizationFrameMessage {
  const VisualizationReady();
}

/// The frame ran the accepted visualization.
final class VisualizationInitialized extends VisualizationFrameMessage {
  const VisualizationInitialized();
}

/// The content's height, in CSS pixels.
final class VisualizationHeight extends VisualizationFrameMessage {
  const VisualizationHeight(this.value);

  final double value;

  @override
  bool operator ==(Object other) =>
      other is VisualizationHeight && other.value == value;

  @override
  int get hashCode => value.hashCode;
}

/// Something in the frame failed, in the frame's words (at most
/// [kVisualizationMaxErrorChars]): untrusted text, to show as plain text only.
final class VisualizationError extends VisualizationFrameMessage {
  const VisualizationError(this.message);

  final String message;

  @override
  bool operator ==(Object other) =>
      other is VisualizationError && other.message == message;

  @override
  int get hashCode => message.hashCode;
}

/// The visualization asks to send [text] as the user's next message
/// (`openwebui.sendMessage`), by the rule of `PageMessages`. The host answers
/// with [VisualizationHostMessage.sendResult] either way. A null [text] (blank,
/// too long, not text) is refused without asking.
final class VisualizationSendMessage extends VisualizationFrameMessage {
  const VisualizationSendMessage({required this.requestId, required this.text});

  final String requestId;
  final String? text;

  @override
  bool operator ==(Object other) =>
      other is VisualizationSendMessage &&
      other.requestId == requestId &&
      other.text == text;

  @override
  int get hashCode => Object.hash(requestId, text);
}

// ---------------------------------------------------------------------------
// Messages to the frame.
// ---------------------------------------------------------------------------

/// The page's surroundings, which `window.openwebui.context` gives the
/// visualization, and the colours its `--owui-*` variables take.
@immutable
final class VisualizationContext {
  const VisualizationContext({
    required this.dark,
    required this.language,
    required this.rightToLeft,
    required this.reducedMotion,
    required this.textScale,
    required this.colors,
  });

  final bool dark;

  /// A BCP 47 tag.
  final String language;
  final bool rightToLeft;
  final bool reducedMotion;
  final double textScale;
  final VisualizationColors colors;

  Map<String, Object?> _context() => {
    'theme': dark ? 'dark' : 'light',
    'language': language,
    'direction': rightToLeft ? 'rtl' : 'ltr',
    'reducedMotion': reducedMotion,
    'textScale': _number(textScale),
  };

  @override
  bool operator ==(Object other) =>
      other is VisualizationContext &&
      other.dark == dark &&
      other.language == language &&
      other.rightToLeft == rightToLeft &&
      other.reducedMotion == reducedMotion &&
      other.textScale == textScale &&
      other.colors == colors;

  @override
  int get hashCode => Object.hash(
    dark,
    language,
    rightToLeft,
    reducedMotion,
    textScale,
    colors,
  );
}

String _number(double value) {
  final rounded = (value * 1000).round() / 1000;
  return rounded == rounded.roundToDouble()
      ? rounded.toInt().toString()
      : rounded.toString();
}

/// The six colours a visualization is styled with, each as 0xAARRGGBB:
/// `--owui-background`, `--owui-surface`, `--owui-text`, `--owui-muted`,
/// `--owui-border` and `--owui-accent`.
@immutable
final class VisualizationColors {
  const VisualizationColors({
    required this.background,
    required this.surface,
    required this.text,
    required this.muted,
    required this.border,
    required this.accent,
  });

  final int background;
  final int surface;
  final int text;
  final int muted;
  final int border;
  final int accent;

  Map<String, String> _css() => {
    'background': _hex(background),
    'surface': _hex(surface),
    'text': _hex(text),
    'muted': _hex(muted),
    'border': _hex(border),
    'accent': _hex(accent),
  };

  static String _hex(int argb) {
    String byte(int shift) =>
        ((argb >> shift) & 0xff).toRadixString(16).padLeft(2, '0');
    return '#${byte(16)}${byte(8)}${byte(0)}${byte(24)}';
  }

  @override
  bool operator ==(Object other) =>
      other is VisualizationColors &&
      other.background == background &&
      other.surface == surface &&
      other.text == text &&
      other.muted == muted &&
      other.border == border &&
      other.accent == accent;

  @override
  int get hashCode =>
      Object.hash(background, surface, text, muted, border, accent);
}

/// The JSON text of a message to the frame, for the host page's deliver
/// function.
abstract final class VisualizationHostMessage {
  /// The sanitizer's source and the page's surroundings, first.
  static String init({
    required String purifierSource,
    required VisualizationContext context,
  }) => jsonEncode({
    'type': 'init',
    'purifierSource': purifierSource,
    'context': context._context(),
    'colors': context.colors._css(),
  });

  /// New surroundings: theme, language, motion, text size.
  static String context(VisualizationContext context) => jsonEncode({
    'type': 'context',
    'context': context._context(),
    'colors': context.colors._css(),
  });

  /// HTML to show with scripts off ([VisualizationState.streaming]).
  static String preview(String html) =>
      jsonEncode({'type': 'preview', 'html': html});

  /// The accepted HTML to run once, with Chart.js's source when it asked
  /// for it.
  static String finalize({required String html, String? chartSource}) =>
      jsonEncode({
        'type': 'finalize',
        'html': html,
        'chartSource': ?chartSource,
        'executeScripts': true,
      });

  /// Whether the text of [VisualizationSendMessage] was sent.
  static String sendResult({required String requestId, required bool sent}) =>
      jsonEncode({
        'type': 'send-message-result',
        'requestId': requestId,
        'sent': sent,
      });
}
