/// An HTML file (one a model wrote in a terminal, say) drawn as a page: which
/// files are, up to what length, and whether a page is missing anything when
/// it may load nothing. The page itself is [wrapSandboxedHtmlDocument]'s with
/// [WebEmbedNetwork.blocked]; its text is untrusted.
library;

import 'web_embed_document.dart';

/// The longest text drawn as a page. A chart exported with its library inside
/// is 4 to 5 MB, and the web view gets the text escaped, in one piece: what
/// may be read to be shown as text is far too much for it.
const int kHtmlFilePageMaxLength = 5 * 1024 * 1024;

/// Whether a file is HTML by its name or its type. The type alone does not
/// tell: a terminal gives any text as `text/plain`.
bool isHtmlFile({required String name, required String contentType}) =>
    _htmlName.hasMatch(name) ||
    contentType.split(';').first.trim().toLowerCase() == 'text/html';

/// A file's text as the page a web view shows, and whether it is missing
/// something there ([htmlFileLoadsOtherFiles]).
typedef HtmlFilePage = ({String document, bool loadsOtherFiles});

/// The page for the text [html], also when it is an address: a file's words
/// never become another site. Near [kHtmlFilePageMaxLength] this takes longer
/// than a frame: run it on a worker.
HtmlFilePage htmlFilePage(String html) => (
  document: wrapSandboxedHtmlDocument(
    html,
    network: WebEmbedNetwork.blocked,
    fillAvailableHeight: true,
  ),
  loadsOtherFiles: htmlFileLoadsOtherFiles(html),
);

final _htmlName = RegExp(r'\.html?$', caseSensitive: false);

/// Whether the page [html] loads something it does not hold itself: a script,
/// a stylesheet, a picture, a frame or the like, from a site or beside the
/// file. An address it only links to is none.
///
/// Read by its markup alone: what a script puts together is not seen. The
/// time grows with the length alone, whatever the text holds: it may be long,
/// and written to be slow to read.
bool htmlFileLoadsOtherFiles(String html) {
  var at = 0;
  while (true) {
    at = html.indexOf('<', at);
    if (at < 0) return false;
    if (html.startsWith('<!--', at)) {
      at = html.indexOf('-->', at + 2);
      if (at < 0) return false;
      continue;
    }
    at++;
    if (at >= html.length || !_isLetter(html.codeUnitAt(at))) continue;
    final (:name, :attributes, :end) = _readTag(html, at);
    // Never closed: no tag, and nothing comes after it.
    if (end == null) return false;
    if (_tagLoads(name, attributes)) return true;
    at = end;
    final closing = _textUntil[name];
    if (closing == null) continue;
    at = closing.allMatches(html, end).firstOrNull?.start ?? html.length;
    if (name == 'style' && _styleLoads(html.substring(end, at)) ||
        name == 'script' &&
            _scriptLoads(
              html.substring(end, at),
              module: attributes['type']?.toLowerCase() == 'module',
            )) {
      return true;
    }
  }
}

/// Elements that hold text up to their own closing tag, not markup.
final _textUntil = {
  for (final name in ['script', 'style', 'textarea', 'title', 'noscript'])
    name: RegExp('</$name', caseSensitive: false),
};

const _attributesRead = {
  'src', 'srcset', 'poster', 'data', 'href', 'xlink:href', //
  'rel', 'style', 'type',
};
const _longestAttributeRead = 10;

/// The tag whose name begins at [at], as a browser reads one: a `>` inside a
/// quoted value does not close it. `end` is after its `>`, null without one.
({String name, Map<String, String> attributes, int? end}) _readTag(
  String html,
  int at,
) {
  int skip(int from, bool Function(int unit) over) {
    var i = from;
    while (i < html.length && over(html.codeUnitAt(i))) {
      i++;
    }
    return i;
  }

  bool inName(int unit) => !_isSpace(unit) && unit != _slash && unit != _close;
  var i = skip(at, inName);
  final name = html.substring(at, i).toLowerCase();
  final attributes = <String, String>{};
  while (true) {
    i = skip(i, (unit) => _isSpace(unit) || unit == _slash);
    if (i >= html.length) break;
    if (html.codeUnitAt(i) == _close) {
      return (name: name, attributes: attributes, end: i + 1);
    }
    final start = i;
    // A `=` that begins a name belongs to it.
    i = skip(i + 1, (unit) => inName(unit) && unit != _equals);
    final attribute = i - start > _longestAttributeRead
        ? ''
        : html.substring(start, i).toLowerCase();
    i = skip(i, _isSpace);
    if (i >= html.length || html.codeUnitAt(i) != _equals) continue;
    i = skip(i + 1, _isSpace);
    if (i >= html.length) break;
    final quote = html[i];
    final int from;
    final int to;
    if (quote == '"' || quote == "'") {
      from = i + 1;
      to = html.indexOf(quote, from);
      if (to < 0) break;
      i = to + 1;
    } else {
      from = i;
      to = i = skip(i, (unit) => !_isSpace(unit) && unit != _close);
    }
    if (_attributesRead.contains(attribute)) {
      attributes.putIfAbsent(attribute, () => html.substring(from, to).trim());
    }
  }
  return (name: name, attributes: attributes, end: null);
}

const _slash = 0x2F;
const _close = 0x3E;
const _equals = 0x3D;

bool _isSpace(int unit) => unit == 0x20 || unit >= 0x09 && unit <= 0x0D;

bool _isLetter(int unit) {
  final lower = unit | 0x20;
  return lower >= 0x61 && lower <= 0x7A;
}

bool _tagLoads(String name, Map<String, String> attributes) {
  if (_styleLoads(attributes['style'] ?? '')) return true;
  if (name == 'link' &&
      !(attributes['rel'] ?? '')
          .toLowerCase()
          .split(RegExp(r'\s'))
          .contains('stylesheet')) {
    return false;
  }
  final loading = switch (name) {
    'script' || 'img' || 'iframe' || 'embed' || 'source' || 'track' ||
    'audio' || 'input' => const ['src', 'srcset'],
    'video' => const ['src', 'poster'],
    'link' => const ['href'],
    'object' => const ['data'],
    'image' => const ['href', 'xlink:href'],
    _ => const <String>[],
  };
  return loading.any((key) => _isOutside(attributes[key] ?? '', 0));
}

bool _styleLoads(String css) => _styleAddress.allMatches(css).any((match) {
  final at = match.end;
  final quoted = at < css.length && (css[at] == '"' || css[at] == "'");
  return _isOutside(css, quoted ? at + 1 : at);
});

/// `from` and an `import` without brackets mean a file only in a [module]:
/// elsewhere they are words like any other.
bool _scriptLoads(String script, {required bool module}) =>
    _scriptAddress.allMatches(script).any((match) {
      final called = match[2] != null;
      final loads = switch (match[1]!) {
        'from' => module && !called,
        'import' => module || called,
        _ => called,
      };
      return loads && _isOutside(script, match.end);
    });

/// Whether the address at [at] is outside the file. One that a script fills
/// in there is not known to be.
bool _isOutside(String text, int at) =>
    at < text.length && _notOutside.matchAsPrefix(text, at) == null;

final _styleAddress = RegExp(r'(?:url\(|@import\b)\s*', caseSensitive: false);
final _scriptAddress = RegExp(
  '\\b(import|from|fetch|importScripts)\\s*(?:(\\()\\s*)?["\'`]',
);
// The last ones: no address at all, or one of its own after `@import`.
final _notOutside = RegExp(
  '(?:data|blob|about|javascript):|#|\\\$\\{|["\'`)\\s]|url\\(',
  caseSensitive: false,
);
