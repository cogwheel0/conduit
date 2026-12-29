import 'package:markdown/markdown.dart' as md;

import 'linear_inline_syntaxes.dart' show conduitGitHubWebExtensionSet;
import 'markdown_code_regions.dart' show offsetsInCode;
import 'reference_definitions.dart';

final _start = RegExp(
  r'!\[|</?(?:img|image|picture|source)(?=[\s/>])',
  caseSensitive: false,
);
final _htmlTag = RegExp(
  '''</?(\\w+)(?:[^>"']|"[^"]*"|'[^']*')*>|</?(\\w+)[^>]*(?:>|\$)''',
);
final _blankLine = RegExp(r'\n[ \t]*\n');
final _attribute = RegExp(
  r'''([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>"']+))''',
);

/// [markdown] with every picture in it as its name alone, in italics: its
/// description, else its file's name, else "Image". Never its address: a
/// reference that a picture used goes with it. In code nothing changes, and a
/// link stays a link, with the reference it uses.
///
/// With [hidesUnused], for an answer, the references that nothing uses go too:
/// the chat hides them. In a person's own text they are its words.
///
/// [section] stands, between blank lines, where a section of an answer was: as
/// at the very end, what is right before it may have been cut off.
String picturesByName(
  String markdown, {
  bool hidesUnused = false,
  String? section,
}) {
  final used = <String>{};
  // Without one of them, or without a reference, what follows may be code no
  // longer.
  var text = markdown.replaceAll('\r\n', '\n');
  final cut = section == null ? null : RegExp('\\s*${RegExp.escape(section)}');
  while (true) {
    var next = _named(text, used, cut);
    if (next == text && (used.isNotEmpty || hidesUnused)) {
      next = _withoutReferences(text, used, all: hidesUnused);
    }
    if (next == text) return text;
    text = next;
  }
}

/// A line that says where a reference leads, with its title, which may be on
/// the next one.
final _definition = RegExp(
  r'^[ \t>]{0,8}(\[)'
  '$notAFootnote'
  r'''((?:[^\[\]\\]|\\.)+)\]:[ \t]*\n?[ \t]*(<[^>\n]*>|[^\s<]\S*)(?:(?:[ \t]+|[ \t]*\n[ \t]*)(?:"[^"\n]*"|'[^'\n]*'|\([^)\n]*\)))?[ \t]*$''',
  multiLine: true,
);

/// [text] without the definitions that a picture [used], or without [all], but
/// for those a link uses.
String _withoutReferences(String text, Set<String> used, {required bool all}) {
  if (!text.contains(']:')) return text;
  final lines = [
    for (final found in definitionsToHide(text, _definition.allMatches(text)))
      if (all || used.contains(_label(found.line[2]!))) found,
  ];
  int bracket(_Definition found) =>
      found.line.start + found.line[0]!.indexOf('[');
  final inCode = offsetsInCode(text, lines.map(bracket).toList());
  lines.removeWhere((found) => inCode.contains(bracket(found)));
  if (lines.isEmpty) return text;
  final linked = _linked(text, lines);
  lines.removeWhere((found) => linked.contains(_label(found.line[2]!)));
  final rest = _without(text, lines);
  // A pipe's marker goes in any case, also where it is shown.
  final unmarked = _without(text, [
    for (final found in lines)
      if (isPipeMarker(found.line[0]!)) found,
  ]);
  // Without its line, the next one can be read as another thing.
  return _words(rest) == _words(unmarked) ? rest : unmarked;
}

/// [text] without [lines].
String _without(String text, List<_Definition> lines) {
  if (lines.isEmpty) return text;
  final out = StringBuffer();
  var cursor = 0;
  for (final (:line, :end) in lines) {
    if (line.start < cursor) continue;
    out.write(text.substring(cursor, line.start));
    final after = _blankAfter.matchAsPrefix(text, end)![0]!;
    final onItsOwn = _blankBefore.hasMatch(text.substring(0, line.start));
    // With its line goes the space after it, where there is space before it.
    cursor = end + (onItsOwn || after.isEmpty ? after.length : 1);
  }
  out.write(text.substring(cursor));
  return out.toString();
}

/// What is shown of [text], or null where the parser fails on it.
String? _words(String text) {
  try {
    return md.Document(extensionSet: conduitGitHubWebExtensionSet)
        .parse(text)
        .map((node) => node.textContent)
        .join('\n')
        .replaceAll(_space, ' ')
        .trim();
  } catch (_) {
    return null;
  }
}

final _space = RegExp(r'\s+');

typedef _Definition = ({RegExpMatch line, int end});

final _blankBefore = RegExp(r'(?:^|\n)[ \t]*\n$|^$');
final _blankAfter = RegExp(r'(?:[ \t]*\n)*');

/// The labels of [lines], definitions in [text], that a link there uses: each
/// is made to lead to a place of its own, and looked for in what the parser
/// made of it.
Set<String> _linked(String text, List<_Definition> lines) {
  final labels = {for (final found in lines) _label(found.line[2]!)}.toList();
  final marked = StringBuffer();
  var cursor = 0;
  for (final (:line, :end) in lines) {
    final label = line[0]!.indexOf(']:') + 2;
    marked
      ..write(text.substring(cursor, line.start + label))
      ..write(' $_place${labels.indexOf(_label(line[2]!))}');
    cursor = end;
  }
  marked.write(text.substring(cursor));
  final found = <String>{};
  void visit(md.Node node) {
    if (node is! md.Element) return;
    final address = node.attributes['href'] ?? node.attributes['src'];
    if (address != null && address.startsWith(_place)) {
      final index = int.tryParse(address.substring(_place.length));
      if (index != null && index < labels.length) found.add(labels[index]);
    }
    node.children?.forEach(visit);
  }

  try {
    md.Document(extensionSet: conduitGitHubWebExtensionSet)
        .parse(marked.toString())
        .forEach(visit);
  } catch (_) {
    // The parser fails on some broken links: whatever is named stays.
    final rest = text.replaceAll(_definition, '');
    return {
      for (final match in RegExp(r'\[([^\[\]]+)\]').allMatches(rest))
        _label(match[1]!),
    };
  }
  return found;
}

const _place = 'conduit-reference:';

/// One pass of [picturesByName]; the references that pictures use join [used].
/// Where [cut] follows, a paragraph may have been cut off.
String _named(String markdown, Set<String> used, Pattern? cut) {
  if (!_start.hasMatch(markdown)) return markdown;
  final starts = [for (final match in _start.allMatches(markdown)) match.start];
  final inCode = offsetsInCode(markdown, starts);
  final references = _references(markdown);
  final out = StringBuffer();
  var cursor = 0;
  for (final start in starts) {
    if (start < cursor || inCode.contains(start)) continue;
    // No picture reaches past its paragraph; one at the very end may have been
    // cut off.
    final end = _blankLine.allMatches(markdown, start).firstOrNull?.start;
    final paragraph = markdown.substring(0, end);
    final cutOff = end == null || cut != null && markdown.startsWith(cut, end);
    final picture = markdown.startsWith('!', start)
        ? _escaped(markdown, start)
              ? null
              : _imageAt(paragraph, start, references, used, cutOff: cutOff)
        : _tagAt(paragraph, start, cutOff: cutOff);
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

_Picture? _imageAt(
  String text,
  int start,
  Map<String, String> references,
  Set<String> used, {
  required bool cutOff,
}) {
  final close = _closing(text, start + 1, '[', ']');
  if (close == null) return null;
  final description = text.substring(start + 2, close);
  final after = close + 1;
  if (text.startsWith('(', after)) {
    final target = _target(text, after + 1);
    if (target != null && (target.closed || cutOff)) {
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
  if (address == null) return null;
  used.add(_label(label));
  return (end: end, name: _name(description, address));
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
({int end, String address, bool closed})? _target(String text, int from) {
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
    if (last < 0) return (end: text.length, address: '', closed: false);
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
      return (end: text.length, address: text.substring(begin), closed: false);
    }
    address = text.substring(begin, index);
  }
  skipSpace();
  if (index >= text.length) {
    return (end: text.length, address: address, closed: false);
  }
  final title = text[index];
  if (title == '"' || title == "'" || title == '(') {
    final last = _afterTitle(text, index, title == '(' ? ')' : title);
    if (last == null) {
      return (end: text.length, address: address, closed: false);
    }
    index = last;
    skipSpace();
    if (index >= text.length) {
      return (end: text.length, address: address, closed: false);
    }
  }
  return text[index] == ')'
      ? (end: index + 1, address: address, closed: true)
      : null;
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

_Picture? _tagAt(String text, int start, {required bool cutOff}) {
  final tag = _htmlTag.matchAsPrefix(text, start);
  if (tag == null || !cutOff && !tag[0]!.endsWith('>')) return null;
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
