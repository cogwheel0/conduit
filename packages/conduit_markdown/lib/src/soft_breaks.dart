import 'package:markdown/markdown.dart' as md;

import 'linear_inline_syntaxes.dart';
import 'markdown_code_regions.dart';

/// Where a text's paragraphs break their lines, by the lines' numbers: [after]
/// those whose end is such a break, [end] the last whose place is certain, when
/// that is not all of them.
typedef SoftBreaks = ({Set<int> after, int? end});

/// The blocks of a text whose tags are shown as text.
final List<md.BlockSyntax> _blocks = List.unmodifiable([
  for (final syntax in conduitGitHubWebExtensionSet.blockSyntaxes)
    if (syntax is md.TableSyntax || syntax is md.FencedCodeBlockSyntax) syntax,
  const md.EmptyBlockSyntax(),
  const md.SetextHeaderSyntax(),
  const md.HeaderSyntax(),
  const md.CodeBlockSyntax(),
  const md.BlockquoteSyntax(),
  const md.HorizontalRuleSyntax(),
  const md.UnorderedListSyntax(),
  const md.OrderedListSyntax(),
  const md.LinkReferenceDefinitionSyntax(),
  const md.ParagraphSyntax(),
]);

List<md.Node> _parse(List<md.Line> lines) {
  List<md.Node> by(Iterable<md.BlockSyntax> syntaxes) => md.BlockParser(
    lines,
    md.Document(blockSyntaxes: syntaxes, withDefaultBlockSyntaxes: false),
  ).parseLines();
  try {
    return by(_blocks);
  } catch (_) {
    // The parser fails on some broken link definitions.
    return by(_blocks.where((it) => it is! md.LinkReferenceDefinitionSyntax));
  }
}

// What is no letter, digit or sign of another script may be markup.
final _word = RegExp(r'[^\x00-\x2F\x3A-\x40\x5B-\x60\x7B-\x7F]');
final _heading = RegExp(r'^h\d$');
final _row = RegExp(r'^[ \t>]*\|');
final _openLine = RegExp(
  r'^[ \t>]*(?:[-+*=_~`#|:. \t]*|\d{1,9}[.)]?[ \t]*|\|.*)$',
);

/// The breaks of [text]'s paragraphs and headings, as `package:markdown` splits
/// it into blocks. Each line is marked where it stands and looked for in what
/// the parser made of the text, so no rule about blocks is written again here.
/// What the lines hold is not parsed.
///
/// A break that a code span may still reach over is left out: whether it does
/// is only known once its end has come.
///
/// What follows a paragraph's line may be its next line or begin something
/// else. Until that shows, the text ends before it: where only a line break has
/// come and, in a text that is [growing], where a `-`, say, may be a list's.
SoftBreaks findSoftBreaks(String text, {required bool growing}) {
  final start = freeCharacter(text);
  final end = freeCharacter('$text$start');
  final source = text.split('\n');
  final after = <int>{};
  final prose = <int>{};
  void paragraph(int first, int last) {
    var ticks = const <int>[];
    for (var line = first; line < last; line++) {
      prose.add(line);
      ticks = _openTicks(ticks, source[line]);
      if (ticks.isEmpty) after.add(line);
    }
    prose.add(last);
  }

  final kept = _linesToParse(source, paragraph);
  final lines = [
    for (final (index, at) in kept.indexed)
      md.Line(_marked(source[at], index, start, end)),
  ];
  final marker = RegExp('$start([0-9a-z]+)$end');
  int? numberOf(String line) {
    final match = marker.firstMatch(line);
    return match == null ? null : int.parse(match[1]!, radix: 36);
  }

  final tables = <int>{};
  var next = 0;
  void visit(md.Node node) {
    if (node is md.Element) {
      if (node.tag == 'table') {
        final first = numberOf(node.textContent);
        if (first != null) tables.add(kept[first]);
        return;
      }
      if (node.tag == 'pre' || node.tag == 'code') return;
      // A heading of signs alone is on no line of its own to look for.
      if (_heading.hasMatch(node.tag) && numberOf(node.textContent) == null) {
        return;
      }
      node.children?.forEach(visit);
      return;
    }
    if (node is! md.UnparsedContent || node.textContent.trim().isEmpty) return;
    final own = node.textContent.split('\n');
    // They stand one under the other in the text, too, and not each could be
    // marked. Where none was, it is the next place that ends with them.
    final at = own.indexWhere((line) => numberOf(line) != null);
    var first = at < 0 ? next : numberOf(own[at])! - at;
    if (at < 0) {
      bool standsAt(int first) => own.indexed.every(
        (it) => _isAlone(it.$2.trim(), source[kept[first + it.$1]].trimRight()),
      );
      while (first + own.length <= kept.length && !standsAt(first)) {
        first++;
      }
      if (first + own.length > kept.length) return;
    }
    next = first + own.length;
    paragraph(kept[first], kept[next - 1]);
  }

  _parse(lines).forEach(visit);
  // The first row of a table right under a paragraph was the paragraph's last
  // line until the next one came, so its break stays. Nobody sees it there.
  after.addAll([
    for (final line in prose)
      if (tables.contains(line + 1) ||
          line + 1 < source.length && _row.hasMatch(source[line + 1]))
        line,
  ]);
  final last = source.length - 1;
  final open =
      source[last].trim().isEmpty ||
      growing && _openLine.hasMatch(source[last]);
  return (
    after: after,
    end: open && prose.contains(last - 1) ? last - 1 : null,
  );
}

/// The lines of [source] that the parser has to see: it takes its time for
/// each. [paragraph] is told of those that need none.
///
/// A line at the margin after a blank one begins anew, whatever came before. A
/// piece between two such lines is a paragraph where each line begins with a
/// letter. Of the others only those with a line that may go on in a paragraph
/// matter, and the last.
List<int> _linesToParse(
  List<String> source,
  void Function(int first, int last) paragraph,
) {
  final fenced = fencedCodeLines(source);
  bool blank(int at) => source[at].trim().isEmpty;
  bool begins(int at) =>
      blank(at - 1) &&
      !blank(at) &&
      !source[at].startsWith(_space) &&
      !(fenced[at] && fenced[at - 1]);
  bool mayGoOn(int at) =>
      !blank(at) &&
      !blank(at - 1) &&
      !fenced[at] &&
      !fenced[at - 1] &&
      !_begins.hasMatch(source[at]);
  final kept = <int>[];
  var from = 0;
  while (from < source.length) {
    var to = from + 1;
    var end = _isWords(source[from]) && !fenced[from] ? to : from;
    var matters = false;
    for (; to < source.length && !begins(to); to++) {
      if (end == to && _isWords(source[to])) end++;
      matters = matters || mayGoOn(to);
    }
    final rest = [for (var at = from; at < to; at++) at];
    if (end > from && rest.skip(end - from).every(blank)) {
      paragraph(from, end - 1);
      kept.addAll(rest.skip(end - from));
    } else if (matters || to == source.length) {
      kept.addAll(rest);
    }
    from = to;
  }
  return kept;
}

final _space = RegExp(r'[ \t]');
final _begins = RegExp(r'^(?:(?:[-*+]|1[.)])[ \t]+[^ \t]|#{1,6}[ \t])');

bool _isWords(String line) {
  if (line.isEmpty) return false;
  final unit = line.codeUnitAt(0) | 0x20;
  return unit >= 0x61 && unit <= 0x7A;
}

final _containers = RegExp(r'(?:[ \t]|>|(?:[*+-]|\d{1,9}[.)])(?=[ \t]|$))*');

/// Whether [text] is all that [line] holds beside its quotes and items.
bool _isAlone(String text, String line) =>
    line.endsWith(text) &&
    _containers.matchAsPrefix(line)!.end >= line.length - text.length;

String _marked(String line, int index, String start, String end) {
  final at = line.lastIndexOf(_word);
  // A mark in an item's number would make it none.
  if (at < _containers.matchAsPrefix(line)!.end) return line;
  return '${line.substring(0, at + 1)}$start${index.toRadixString(36)}$end'
      '${line.substring(at + 1)}';
}

final _ticks = RegExp(r'\\[^`]|\\?`+');

/// The runs of backticks still without an end after [line], given those before
/// it: the first may turn out to begin a code span.
List<int> _openTicks(List<int> before, String line) {
  if (!line.contains('`')) return before;
  final open = [...before];
  for (final match in _ticks.allMatches(line)) {
    final run = match[0]!;
    if (!run.endsWith('`')) continue;
    // Escaped outside a span only, and then its first tick alone.
    final escaped = run.startsWith(r'\');
    final length = run.length - (escaped ? 1 : 0);
    final begun = open.indexOf(length);
    if (begun >= 0) {
      open.length = begun;
    } else if (!escaped) {
      open.add(length);
    } else if (length > 1) {
      open.add(length - 1);
    }
  }
  return open;
}

/// A character that [text] doesn't hold.
String freeCharacter(String text) {
  var free = 0xE100;
  while (text.contains(String.fromCharCode(free))) {
    free++;
  }
  return String.fromCharCode(free);
}
