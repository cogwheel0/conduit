import 'package:markdown/markdown.dart' as md;

import 'linear_inline_syntaxes.dart' show conduitGitHubWebExtensionSet;
import 'markdown_code_regions.dart' show offsetsInCode;

final _start = RegExp(
  r'!\[|</?(?:img|image|picture|source)(?=[\s/>])',
  caseSensitive: false,
);
final _htmlTag = RegExp(
  '''</?(\\w+)(?:[^>"']|"[^"]*"|'[^']*')*>|</?(\\w+)[^>]*(?:>|\$)''',
);
final _attribute = RegExp(
  r'''([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>"']+))''',
);

/// [markdown] with every picture in it as its name alone, in italics: its
/// description, else its file's name, else "Image". Never its address. In code
/// nothing changes, and a link stays a link.
String picturesByName(String markdown) {
  // Without one of them, what follows may be code no longer.
  for (var text = markdown; ;) {
    final named = _named(text);
    if (named == text) return text;
    text = named;
  }
}

String _named(String markdown) {
  if (!_start.hasMatch(markdown)) return markdown;
  final starts = [for (final match in _start.allMatches(markdown)) match.start];
  final inCode = offsetsInCode(markdown, starts);
  final references = _references(markdown);
  final out = StringBuffer();
  var cursor = 0;
  for (final start in starts) {
    if (start < cursor || inCode.contains(start)) continue;
    final picture = markdown.startsWith('!', start)
        ? _escaped(markdown, start)
              ? null
              : _imageAt(markdown, start, references)
        : _tagAt(markdown, start);
    if (picture == null) continue;
    out
      ..write(markdown.substring(cursor, start))
      ..write(picture.name.isEmpty ? '' : '*${picture.name}*');
    cursor = picture.end;
  }
  out.write(markdown.substring(cursor));
  return out.toString();
}

/// Where each reference definition of [markdown] leads, by its label.
Map<String, String> _references(String markdown) {
  if (!markdown.contains(']:')) return const {};
  final document = md.Document(extensionSet: conduitGitHubWebExtensionSet);
  try {
    document.parse(markdown);
  } catch (_) {
    // The parser fails on some broken links; the definitions come first.
  }
  return {
    for (final MapEntry(:key, :value) in document.linkReferences.entries)
      _label(key): value.destination,
  };
}

String _label(String text) =>
    text.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

bool _escaped(String text, int index) {
  var slashes = 0;
  while (index - slashes > 0 && text[index - slashes - 1] == r'\') {
    slashes++;
  }
  return slashes.isOdd;
}

typedef _Picture = ({int end, String name});

_Picture? _imageAt(String text, int start, Map<String, String> references) {
  final close = _closing(text, start + 1, '[', ']');
  if (close == null) return null;
  final description = text.substring(start + 2, close);
  final after = close + 1;
  if (text.startsWith('(', after)) {
    final target = _target(text, after + 1);
    if (target != null) {
      return (end: target.end, name: _name(description, target.address));
    }
  }
  var end = after;
  var label = description;
  if (text.startsWith('[', after)) {
    final last = text.indexOf(']', after);
    if (last > 0) {
      final given = text.substring(after + 1, last);
      if (given.trim().isEmpty || references.containsKey(_label(given))) {
        end = last + 1;
        if (given.trim().isNotEmpty) label = given;
      }
    }
  }
  final address = references[_label(label)];
  return address == null ? null : (end: end, name: _name(description, address));
}

/// Where the bracket that opens at [open] closes, with those inside it.
int? _closing(String text, int open, String opening, String closing) {
  var depth = 0;
  for (var index = open; index < text.length; index++) {
    final char = text[index];
    if (char == r'\') {
      index++;
    } else if (char == opening) {
      depth++;
    } else if (char == closing && --depth == 0) {
      return index;
    }
  }
  return null;
}

/// The address, and the title after it, that [from] begins, up to its closing
/// bracket; or up to the end for an answer that was cut off within it.
({int end, String address})? _target(String text, int from) {
  var index = from;
  void skipSpace() {
    while (index < text.length && text[index].trim().isEmpty) {
      index++;
    }
  }

  skipSpace();
  final begin = index;
  final String address;
  if (text.startsWith('<', index)) {
    final last = text.indexOf('>', index);
    if (last < 0) return (end: text.length, address: '');
    address = text.substring(index + 1, last);
    index = last + 1;
  } else {
    var depth = 0;
    while (index < text.length) {
      final char = text[index];
      if (char == r'\') {
        index += 2;
        continue;
      }
      if (char.trim().isEmpty || char == ')' && depth == 0) break;
      if (char == '(') depth++;
      if (char == ')') depth--;
      index++;
    }
    if (index >= text.length) {
      return (end: text.length, address: text.substring(begin));
    }
    address = text.substring(begin, index);
  }
  skipSpace();
  if (index >= text.length) return (end: text.length, address: address);
  final title = text[index];
  if (title == '"' || title == "'" || title == '(') {
    final last = _afterTitle(text, index, title == '(' ? ')' : title);
    if (last == null) return (end: text.length, address: address);
    index = last;
    skipSpace();
    if (index >= text.length) return (end: text.length, address: address);
  }
  return text[index] == ')' ? (end: index + 1, address: address) : null;
}

int? _afterTitle(String text, int open, String closing) {
  for (var index = open + 1; index < text.length; index++) {
    if (text[index] == r'\') {
      index++;
    } else if (text[index] == closing) {
      return index + 1;
    }
  }
  return null;
}

_Picture? _tagAt(String text, int start) {
  final tag = _htmlTag.matchAsPrefix(text, start);
  if (tag == null) return null;
  final kind = (tag[1] ?? tag[2])!.toLowerCase();
  if (kind == 'picture' || kind == 'source' || text.startsWith('</', start)) {
    return (end: tag.end, name: '');
  }
  final attributes = {
    for (final match in _attribute.allMatches(tag[0]!))
      match[1]!.toLowerCase(): match[2] ?? match[3] ?? match[4] ?? '',
  };
  return (
    end: tag.end,
    name: _name(
      attributes['alt'] ?? '',
      attributes['src'] ??
          attributes['href'] ??
          attributes['srcset']?.trim().split(RegExp(r'\s')).first ??
          '',
    ),
  );
}

String _name(String description, String address) {
  // A picture inside the description is one more name.
  final words = picturesByName(description)
      .replaceAll(RegExp(r'[*\[\]<>]'), '')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  if (words.isNotEmpty) return words;
  return _fileName(address) ?? 'Image';
}

/// The name of the file at [address], where it has one.
String? _fileName(String address) {
  final Uri uri;
  try {
    uri = Uri.parse(address.trim());
  } on FormatException {
    return null;
  }
  if (uri.scheme == 'data' || uri.scheme == 'blob') return null;
  final String name;
  try {
    name = uri.pathSegments.lastOrNull ?? '';
  } on ArgumentError {
    return null;
  } on FormatException {
    return null;
  }
  return RegExp(r'^[^/\\*\[\]<>]+\.\w{2,5}$').hasMatch(name) ? name : null;
}
