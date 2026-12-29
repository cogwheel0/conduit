import 'dart:math' show Random;

import 'package:markdown/markdown.dart' as md;
import 'package:meta/meta.dart';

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
  var settled = false;
  while (true) {
    final named = _named(text, used, cut);
    if (named != text) {
      text = named;
      settled = false;
      continue;
    }
    if (settled || used.isEmpty && !hidesUnused) return text;
    final (rest, :again) = _withoutReferences(text, used, all: hidesUnused);
    if (rest == text) return text;
    text = rest;
    settled = !again;
  }
}

/// How many characters the parser was given, and were looked at before the
/// definitions.
@visibleForTesting
int charactersRead = 0;

/// A line that says where a reference leads, with its title, which may be on
/// the next one.
final _definition = RegExp(
  r'^[ \t>]{0,8}(\[)'
  '$notAFootnote'
  r'''((?:[^\[\]\\]|\\.)+)\]:[ \t]*\n?[ \t]*(<[^>\n]*>|[^\s<]\S*)(?:(?:[ \t]+|[ \t]*\n[ \t]*)(?:"[^"\n]*"|'[^'\n]*'|\([^)\n]*\)))?[ \t]*$''',
  multiLine: true,
);

/// [text] without the definitions that a picture [used], or without [all], but
/// for those a link uses. `again` where more may go once these are gone.
(String, {bool again}) _withoutReferences(
  String text,
  Set<String> used, {
  required bool all,
}) {
  if (!text.contains(']:')) return (text, again: false);
  final lines = [
    for (final found in definitionsToHide(text, _definition.allMatches(text)))
      if (all || used.contains(_label(found.line[2]!))) found,
  ];
  if (lines.isEmpty) return (text, again: false);
  final place = _placeFor(text);
  final read = _read(_written(text, lines, place: place), place, lines.length);
  if (read == null) return (text, again: false);
  final linked = {
    for (final index in read.linked) _label(lines[index].line[2]!),
  };
  // What is shown is no definition to the parser. A pipe's marker goes there, too.
  final markers = <int>{};
  final goes = <int>{};
  for (final (index, (:line, end: _)) in lines.indexed) {
    if (read.inCode.contains(index) || linked.contains(_label(line[2]!))) {
      continue;
    }
    if (isPipeMarker(line[0]!)) {
      markers.add(index);
    } else if (!read.shown.contains(index)) {
      goes.add(index);
    }
  }
  if (markers.isNotEmpty) {
    return (_written(text, lines, without: markers), again: true);
  }
  if (goes.isEmpty) return (text, again: false);
  // Without its line, what is around it can be read as another thing: two lists
  // as one, or the next line as a definition.
  final alone = text.contains('<') ? const <int>{} : _alone(text, lines, goes);
  final apart =
      alone.length == goes.length ||
      _read(
            _written(text, lines, without: goes, place: place),
            place,
            lines.length,
          )?.drawn ==
          read.drawn;
  return (_written(text, lines, without: apart ? goes : alone), again: false);
}

/// Those of the [lines] that [goes] whose place nothing can go on over: at the
/// margin, below an empty line or another there, and above the end, an empty line
/// and words at the margin, or another that [goes]. That one stands there still if
/// it isn't one of these.
Set<int> _alone(String text, List<_Definition> lines, Set<int> goes) {
  final alone = <int>{};
  var begins = -1;
  for (final (index, (:line, :end)) in lines.indexed) {
    if (!line[0]!.startsWith(_atMargin) ||
        line.start != begins && !_isBlankAbove(text, line.start)) {
      continue;
    }
    begins = end + 1;
    if (goes.contains(index) &&
        (goes.contains(index + 1) && lines[index + 1].line.start == begins ||
            _wordsBehind.matchAsPrefix(text, end) != null)) {
      alone.add(index);
    }
  }
  return alone;
}

final _atMargin = RegExp(r' {0,3}\[');
final _wordsBehind = RegExp(
  r'[ \t]*\n(?:[ \t]*\n)+(?=[^ \t\n])(?!(?:[-*+]|\d{1,9}[.)])(?:[ \t\n]|$))|'
  r'[ \t\n]*$',
);

/// [text], of whose definitions [lines] those of [without] go. With a [place], the
/// others lead each to one of its own there, by its number.
String _written(
  String text,
  List<_Definition> lines, {
  Set<int> without = const {},
  String? place,
}) {
  final out = StringBuffer();
  var cursor = 0;
  for (final (index, (:line, :end)) in lines.indexed) {
    if (line.start < cursor) continue;
    if (without.contains(index)) {
      out.write(text.substring(cursor, line.start));
      final after = _blankAfter.matchAsPrefix(text, end)![0]!;
      // With its line goes the space after it, where there is space before it.
      cursor =
          end +
          (_isBlankAbove(text, line.start) || after.isEmpty ? after.length : 1);
    } else if (place != null) {
      // Its address alone, as the rest may be no part of a definition.
      final written = line[0]!;
      final name = written.indexOf('[') + 1 + line[2]!.length + 2;
      final address = written.indexOf(line[3]!, name);
      out
        ..write(text.substring(cursor, line.start + address))
        ..write('$place$index;');
      cursor = line.start + address + line[3]!.length;
    }
  }
  out.write(text.substring(cursor));
  return out.toString();
}

/// Whether the line above the one that begins at [start] is empty, or there is
/// none.
bool _isBlankAbove(String text, int start) {
  var at = start - 2;
  while (at >= 0 && (text[at] == ' ' || text[at] == '\t')) {
    at--;
    charactersRead++;
  }
  return at < 0 || text[at] == '\n';
}

typedef _Definition = ({RegExpMatch line, int end});

final _blankAfter = RegExp(r'(?:[ \t]*\n)*');

/// What the parser makes of [text], of whose [many] definitions each leads to its
/// [place] ([_written]): what is drawn, and by their numbers those that a link leads
/// to, that are shown and that are so in code. Null where it fails.
({String drawn, Set<int> linked, Set<int> shown, Set<int> inCode})? _read(
  String text,
  String place,
  int many,
) {
  charactersRead += text.length;
  final List<md.Node> nodes;
  try {
    nodes = md.Document(extensionSet: conduitGitHubWebExtensionSet).parse(text);
  } catch (_) {
    return null;
  }
  final placed = RegExp('${RegExp.escape(place)}(\\d+);');
  int? number(Match? found) {
    final index = int.tryParse(found?[1] ?? '');
    return index != null && index < many ? index : null;
  }

  final drawn = StringBuffer();
  final linked = <int>{};
  final shown = <int>{};
  final inCode = <int>{};
  void visit(md.Node node, {required bool code}) {
    if (node is md.Element) {
      final address = node.attributes['href'] ?? node.attributes['src'] ?? '';
      if (number(placed.matchAsPrefix(address)) case final index?) {
        linked.add(index);
      }
      // A quote of definitions alone is nothing to keep.
      if (node.tag == 'blockquote' && (node.children?.isEmpty ?? true)) return;
      drawn.write('<${node.tag} ${node.attributes['start'] ?? ''}>');
      for (final child in node.children ?? const <md.Node>[]) {
        visit(child, code: code || node.tag == 'code' || node.tag == 'pre');
      }
      drawn.write('</>');
    } else {
      drawn.write(node.textContent);
      for (final found in placed.allMatches(node.textContent)) {
        if (number(found) case final index?) (code ? inCode : shown).add(index);
      }
    }
  }

  for (final node in nodes) {
    visit(node, code: false);
  }
  return (
    drawn: '$drawn'.replaceAll(_space, ' '),
    linked: linked,
    shown: shown,
    inCode: inCode,
  );
}

final _space = RegExp(r'\s+');

/// Where the definitions of [text] lead while it is read. The number is drawn, so
/// that no text can have the same, however it writes it.
String _placeFor(String text) {
  while (true) {
    final number = '${placeNumbers.nextInt(0x7fffffff)}';
    if (!text.contains(number)) return 'place-$number:';
  }
}

@visibleForTesting
Random placeNumbers = Random();

/// One pass of [picturesByName]; the references that pictures use join [used].
/// Where [cut] follows, a paragraph may have been cut off.
String _named(String markdown, Set<String> used, Pattern? cut) {
  if (!_start.hasMatch(markdown)) return markdown;
  final starts = [for (final match in _start.allMatches(markdown)) match.start];
  final inCode = offsetsInCode(markdown, starts);
  final references = _references(markdown);
  final out = StringBuffer();
  var cursor = 0;
  int? end = -1;
  var paragraph = '';
  for (final start in starts) {
    if (start < cursor || inCode.contains(start)) continue;
    // No picture reaches past its paragraph; one at the very end may have been
    // cut off.
    if (end != null && end < start) {
      end = _blankLine.allMatches(markdown, start).firstOrNull?.start;
      paragraph = markdown.substring(0, end);
    }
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

String _label(String text) => text.trim().replaceAll(_space, ' ').toLowerCase();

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
