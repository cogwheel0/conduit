/// An HTML file (one a model wrote in a terminal, say) drawn as a page: which
/// files are, up to what length, and whether a page is missing anything when
/// it may load nothing. The page itself is [wrapSandboxedHtmlDocument]'s with
/// [WebEmbedNetwork.blocked]; its text is untrusted.
library;

import 'dart:math' show min;

import 'html_tags.dart';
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
/// than a frame: run it on a worker. [serverRule] as
/// [wrapSandboxedHtmlDocument]'s.
HtmlFilePage htmlFilePage(({String html, String serverRule}) file) => (
  document: wrapSandboxedHtmlDocument(
    file.html,
    serverRule: file.serverRule,
    network: WebEmbedNetwork.blocked,
    fillAvailableHeight: true,
  ),
  loadsOtherFiles: htmlFileLoadsOtherFiles(file.html),
);

final _htmlName = RegExp(r'\.html?$', caseSensitive: false);

/// Whether the page [html] loads something it does not hold itself: a script,
/// a stylesheet, a picture, a frame or the like, from a site or beside the
/// file. An address it only links to is none.
///
/// Read by its markup alone: what a script puts together is not seen. The
/// time grows with the length alone, whatever the text holds: it may be long,
/// and written to be slow to read.
bool htmlFileLoadsOtherFiles(String html) => _loads(html, _isOutside);

/// As [htmlFileLoadsOtherFiles], for a page whose own files are under [folder]
/// and beside it: whether it loads something that is not among them, of another
/// site or elsewhere on its own.
bool htmlPageLoadsOtherSites(String html, {required Uri folder}) =>
    _loadsAt(html, folder, own: false);

/// Whether such a page loads any of its own files.
bool htmlPageLoadsOwnFiles(String html, {required Uri folder}) =>
    _loadsAt(html, folder, own: true);

bool _loadsAt(String html, Uri folder, {required bool own}) {
  // Where the address read last ends. What looks like one inside it is none,
  // and reading each of those to its end could take for ever.
  var last = '';
  var past = 0;
  return _loads(html, (text, at) {
    if (!_isOutside(text, at) || identical(text, last) && at < past) {
      return false;
    }
    final ahead = text.substring(at, min(at + _longestAddress, text.length));
    final end = ahead.indexOf(_addressEnd);
    final words = end < 0 ? ahead : ahead.substring(0, end);
    last = text;
    past = at + words.length;
    final address = Uri.tryParse(words.replaceAll(_leftOut, ''));
    return address != null &&
        _isUnder(folder, folder.resolveUri(address)) == own;
  });
}

bool _isUnder(Uri folder, Uri target) =>
    target.scheme == folder.scheme &&
    target.host == folder.host &&
    target.port == folder.port &&
    target.path.startsWith(folder.path);

const _longestAddress = 4096;
final _addressEnd = RegExp('["\'`) \\f]');
// A browser reads an address as if these were not in it.
final _leftOut = RegExp(r'[\t\n\r]');

/// Whether the address in a text at a place is one that is asked about.
typedef _AsksFor = bool Function(String text, int at);

bool _loads(String html, _AsksFor asks) => htmlTags(html).any(
  (tag) =>
      _tagLoads(tag.name, tag.attributes, asks) ||
      tag.name == 'style' && _styleLoads(tag.text, asks) ||
      tag.name == 'script' &&
          _scriptLoads(
            tag.text,
            asks,
            module: tag.attributes['type']?.toLowerCase() == 'module',
          ),
);

bool _tagLoads(
  String name,
  Map<String, String> attributes,
  _AsksFor asks,
) {
  if (_styleLoads(attributes['style'] ?? '', asks)) return true;
  if (const {'img', 'source'}.contains(name) &&
      (attributes['srcset'] ?? '')
          .split(RegExp(r'\s+'))
          .any((word) => !_srcsetSize.hasMatch(word) && asks(word, 0))) {
    return true;
  }
  if (name == 'link' &&
      !(attributes['rel'] ?? '')
          .toLowerCase()
          .split(RegExp(r'\s'))
          .contains('stylesheet')) {
    return false;
  }
  final loading = switch (name) {
    'script' || 'img' || 'iframe' || 'embed' || 'source' || 'track' ||
    'audio' || 'input' => const ['src'],
    'video' => const ['src', 'poster'],
    'link' => const ['href'],
    'object' => const ['data'],
    'image' || 'use' => const ['href', 'xlink:href'],
    'body' || 'table' || 'thead' || 'tbody' || 'tfoot' || 'tr' || 'td' ||
    'th' => const ['background'],
    _ => const <String>[],
  };
  return loading.any((key) => asks(attributes[key] ?? '', 0));
}

bool _styleLoads(String css, _AsksFor asks) => _styleAddress.allMatches(css).any((match) {
  final at = match.end;
  final quoted = at < css.length && (css[at] == '"' || css[at] == "'");
  return asks(css, quoted ? at + 1 : at);
});

/// `from` and an `import` without brackets mean a file only in a [module]:
/// elsewhere they are words like any other.
bool _scriptLoads(String script, _AsksFor asks, {required bool module}) =>
    _scriptAddress.allMatches(script).any((match) {
      final called = match[2] != null;
      final loads = switch (match[1]!) {
        'from' => module && !called,
        'import' => module || called,
        _ => called,
      };
      return loads && asks(script, match.end);
    });

/// Whether the address at [at] is outside the file. One that a script fills
/// in there is not known to be.
bool _isOutside(String text, int at) =>
    at < text.length && _notOutside.matchAsPrefix(text, at) == null;

// Beside an address: how wide or dense its picture is.
final _srcsetSize = RegExp(r'^[\d.]+[wxh],?$|^,$');
final _styleAddress = RegExp(r'(?:url\(|@import\b)\s*', caseSensitive: false);
final _scriptAddress = RegExp(
  '\\b(import|from|fetch|importScripts)\\s*(?:(\\()\\s*)?["\'`]',
);
// The last ones: no address at all, or one of its own after `@import`.
final _notOutside = RegExp(
  '(?:data|blob|about|javascript):|#|\\\$\\{|["\'`)\\s]|url\\(',
  caseSensitive: false,
);
