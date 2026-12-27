/// A page's tags, read from its text as a browser reads them.
library;

/// An opening tag: the attributes in [_attributesRead] and, for an element that
/// holds text and no markup, that text.
typedef HtmlTag = ({String name, Map<String, String> attributes, String text});

/// The opening tags of [html], comments and the text of scripts and the like
/// left out. The time grows with the length alone, whatever the text holds: it
/// may be long, and written to be slow to read.
Iterable<HtmlTag> htmlTags(String html) sync* {
  var at = 0;
  while (true) {
    at = html.indexOf('<', at);
    if (at < 0) return;
    if (html.startsWith('<!--', at)) {
      final comment = _comment.matchAsPrefix(html, at);
      if (comment == null) return;
      at = comment.end;
      continue;
    }
    at++;
    if (at >= html.length || !_isLetter(html.codeUnitAt(at))) continue;
    final (:name, :attributes, :end) = _readTag(html, at);
    // Never closed: no tag, and nothing comes after it.
    if (end == null) return;
    at = end;
    if (name == 'plaintext') return;
    final closing = _textUntil[name];
    if (closing != null) {
      at = closing.allMatches(html, end).firstOrNull?.start ?? html.length;
    }
    yield (
      name: name,
      attributes: attributes,
      text: html.substring(end, at),
    );
  }
}

/// Elements that hold text up to their own closing tag, not markup.
final _textUntil = {
  for (final name in [
    'script', 'style', 'textarea', 'title', 'noscript', //
    'xmp', 'iframe', 'noembed', 'noframes',
  ])
    name: RegExp('</$name(?=[\\s/>])', caseSensitive: false),
};
final _comment = RegExp(r'<!--(?:-?>|[\s\S]*?--!?>)');

const _attributesRead = {
  'src', 'srcset', 'poster', 'data', 'href', 'xlink:href', //
  'rel', 'style', 'type', 'background',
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
  final nameEnd = skip(at, inName);
  final name = html.substring(at, nameEnd).toLowerCase();
  final attributes = <String, String>{};
  var i = nameEnd;
  while (true) {
    i = skip(i, (unit) => _isSpace(unit) || unit == _slash);
    if (i >= html.length) break;
    if (html.codeUnitAt(i) == _close) {
      return (
        name: name,
        attributes: attributes,
        end: i + 1,
      );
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
      attributes.putIfAbsent(
        attribute,
        () => _decoded(html.substring(from, to)).trim(),
      );
    }
  }
  return (
    name: name,
    attributes: attributes,
    end: null,
  );
}

/// An attribute's [value] with its character references read: those by number,
/// and the names an address can be disguised with.
String _decoded(String value) => value.contains('&')
    ? value.replaceAllMapped(_reference, (match) {
        final number = match[1] != null
            ? int.parse(match[1]!)
            : match[2] != null
            ? int.parse(match[2]!, radix: 16)
            : null;
        if (number == null) return _named[match[3]]!;
        return number > 0x10FFFF ? '' : String.fromCharCode(number);
      })
    : value;

final _reference = RegExp(
  '&(?:#([0-9]{1,8});?|#[xX]([0-9a-fA-F]{1,8});?|(${_named.keys.join('|')});)',
);
const _named = {
  'amp': '&', 'colon': ':', 'sol': '/', 'period': '.', 'quot': '"', //
  'apos': "'", 'num': '#', 'Tab': '\t', 'NewLine': '\n',
};

const _slash = 0x2F;
const _close = 0x3E;
const _equals = 0x3D;

bool _isSpace(int unit) => unit == 0x20 || unit >= 0x09 && unit <= 0x0D;

bool _isLetter(int unit) {
  final lower = unit | 0x20;
  return lower >= 0x61 && lower <= 0x7A;
}

/// The doctype a page starts with, which has to stay first for the page to be
/// laid out as written. Comments may come before it and it still counts, so
/// they are in the match.
final RegExp leadingDoctype = RegExp(
  r'^\s*(?:<!--[^-]*(?:-(?!->)[^-]*)*-->\s*)*<!doctype[^>]*>',
  caseSensitive: false,
);
