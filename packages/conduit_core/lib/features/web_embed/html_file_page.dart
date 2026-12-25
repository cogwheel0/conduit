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
/// Read by its markup alone, in one pass over a text of any length: what a
/// script puts together is not seen.
bool htmlFileLoadsOtherFiles(String html) {
  var at = 0;
  while (true) {
    final tag = _tag.allMatches(html, at).firstOrNull;
    // Between the tags: styles.
    if (_loadedByStyle.hasMatch(html.substring(at, tag?.start))) return true;
    if (tag == null) return false;
    at = tag.end;
    if (tag[0] == '<!--') {
      at = _end(_commentEnd, html, at);
      continue;
    }
    final name = tag[1]!.toLowerCase();
    if (_tagLoads(name, tag[2]!)) return true;
    if (name == 'script') {
      final end = _end(_scriptEnd, html, at);
      if (_loadedByScript.hasMatch(html.substring(at, end))) return true;
      at = end;
    }
  }
}

int _end(RegExp mark, String html, int from) =>
    mark.allMatches(html, from).firstOrNull?.start ?? html.length;

bool _tagLoads(String name, String attributes) {
  if (_loadedByStyle.hasMatch(attributes)) return true;
  final loading = switch (name) {
    'script' || 'img' || 'iframe' || 'embed' || 'source' || 'track' ||
    'audio' || 'input' => const {'src', 'srcset'},
    'video' => const {'src', 'poster'},
    'link' => const {'href'},
    'object' => const {'data'},
    'image' => const {'href', 'xlink:href'},
    _ => const <String>{},
  };
  if (loading.isEmpty) return false;
  final values = {
    for (final attribute in _attribute.allMatches(attributes))
      attribute[1]!.toLowerCase():
          (attribute[2] ?? attribute[3] ?? attribute[4]!).trim(),
  };
  if (name == 'link' &&
      !(values['rel'] ?? '').toLowerCase().split(' ').contains('stylesheet')) {
    return false;
  }
  return loading.any((key) {
    final value = values[key] ?? '';
    return value.isNotEmpty && !_ownAddress.hasMatch(value);
  });
}

// No `<` within a tag: a text of opening brackets alone is read once.
final _tag = RegExp(r'<!--|<([a-zA-Z][a-zA-Z0-9]*)\b([^<>]*)>');
final _commentEnd = RegExp('-->');
final _scriptEnd = RegExp('</script', caseSensitive: false);
final _attribute = RegExp(
  '([a-zA-Z:-]+)\\s*=\\s*(?:"([^"]*)"|\'([^\']*)\'|([^\\s"\'>]+))',
);
final _ownAddress = RegExp('^(?:data:|blob:|about:|#)', caseSensitive: false);
final _loadedByStyle = RegExp(
  '(?:url\\(\\s*["\']?|@import\\s+["\'])(?:https?:)?//',
  caseSensitive: false,
);
final _loadedByScript = RegExp(
  '\\b(?:from|import|fetch|importScripts)\\s*\\(?\\s*["\'`](?:https?:)?//',
);
