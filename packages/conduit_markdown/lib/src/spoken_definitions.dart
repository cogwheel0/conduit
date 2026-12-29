import 'package:markdown/markdown.dart' as md;
import 'package:meta/meta.dart';

import 'linear_inline_syntaxes.dart'
    show LongAlphanumericRunSyntax, conduitGitHubWebExtensionSet;
import 'reference_definitions.dart';

/// [text], whose code is put away, without the reference definitions that the
/// chat doesn't show: those it takes out line by line ([atMargin], by
/// [definitionsToHide]), and of what is left those that `package:markdown`
/// reads. Nor does it have the footnotes nothing refers to, which the chat
/// drops.
///
/// Still [growing], it ends before what may become a definition, and before a
/// footnote nothing refers to yet: nothing is said and then hidden, nor comes
/// up before what was said. [asWritten] puts the code of a part back.
String withoutDefinitions(
  String text, {
  required RegExp atMargin,
  required bool growing,
  String Function(String part)? asWritten,
  @visibleForTesting List<md.InlineSyntax> also = const [],
}) {
  if (growing) {
    final last = _unfinished.firstMatch(text);
    if (last != null) {
      final before = _without(
        text.substring(0, last.start),
        atMargin,
        growing,
        asWritten,
        also,
      );
      if (_marker.hasMatch(last[0]!) ||
          _contained.matchAsPrefix(last[0]!) != null ||
          !continuesParagraph(before, before.length)) {
        return before;
      }
    }
  }
  return _without(text, atMargin, growing, asWritten, also);
}

String _without(
  String text,
  RegExp atMargin,
  bool growing,
  String Function(String part)? asWritten,
  List<md.InlineSyntax> also,
) {
  if (!text.contains(']:')) return text;
  final kept = StringBuffer();
  var from = 0;
  for (final (:line, :end) in definitionsToHide(
    text,
    atMargin.allMatches(text),
    asWritten: asWritten,
  )) {
    kept.write(text.substring(from, line.start));
    from = end;
  }
  kept.write(text.substring(from));
  return _asRead(kept.toString(), growing, also);
}

/// [text] without what the parser reads as a definition or an unused footnote.
/// Every place that could be the end of a name has its number, which goes
/// through the parser with it, so no rule about blocks is written again here.
String _asRead(String text, bool growing, List<md.InlineSyntax> also) {
  final lines = text.split('\n');
  final marked = StringBuffer();
  final lineOf = <int>[];
  var from = 0;
  var line = 0;
  var footnotes = false;
  for (final name in _names.allMatches(text)) {
    if (name[1] == null && name[2] == null) continue;
    for (var at = from; at < name.end; at++) {
      if (text.codeUnitAt(at) == 0x0A) line++;
    }
    // In a footnote's name it would no longer be the one referred to.
    final footnote = name[1] != null;
    final at = footnote ? name.end : name.start;
    marked
      ..write(text.substring(from, at))
      ..write('$_mark${lineOf.length}$_mark')
      ..write(text.substring(at, name.end));
    from = name.end;
    lineOf.add(line);
    footnotes |= footnote;
  }
  if (lineOf.isEmpty || text.contains(_mark)) return text;
  marked.write(text.substring(from));
  // A block of code put away ends a paragraph, as a heading does.
  final source = [
    for (final line
        in marked.toString().replaceAll(_blockPutAway, '# x').split('\n'))
      md.Line(line),
  ];
  final definitions = _Definitions();
  final notes = _Footnotes();
  final document = md.Document(
    withDefaultBlockSyntaxes: false,
    // A long run of letters is taken at once, not tried again at each of them.
    inlineSyntaxes: [LongAlphanumericRunSyntax(), ...also],
    extensionSet: md.ExtensionSet([
      for (final syntax in conduitGitHubWebExtensionSet.blockSyntaxes)
        syntax is md.FootnoteDefSyntax ? notes : syntax,
      // The parser's own, with one for definitions and not two: it gives up on
      // a line that too many take for theirs and leave.
      const md.EmptyBlockSyntax(),
      const md.HtmlBlockSyntax(),
      const md.SetextHeaderSyntax(),
      const md.HeaderSyntax(),
      const md.CodeBlockSyntax(),
      const md.BlockquoteSyntax(),
      const md.HorizontalRuleSyntax(),
      const md.UnorderedListSyntax(),
      const md.OrderedListSyntax(),
      definitions,
      const md.ParagraphSyntax(),
    ], conduitGitHubWebExtensionSet.inlineSyntaxes),
  );
  final hidden = <int>{};
  var end = lines.length;
  try {
    if (footnotes) {
      // Only what refers to a footnote tells whether it is shown.
      final shown = Set<md.Node>.identity();
      _collect(document.parseLineList(source), shown);
      for (final (note, read) in notes.read) {
        if (shown.contains(note)) continue;
        final first = lineOf[read.name] - read.above;
        if (growing && first < end) end = first;
        for (var i = 0; i < read.lines; i++) {
          hidden.add(first + i);
        }
      }
    } else {
      md.BlockParser(source, document).parseLines();
    }
  } catch (_) {
    // It fails on some broken ones: what it found by then counts.
  }
  for (final read in definitions.read) {
    final first = lineOf[read.name] - read.above;
    for (var i = 0; i < read.lines; i++) {
      hidden.add(first + i);
    }
  }
  if (hidden.isEmpty) return text;
  return [for (var i = 0; i < end; i++) hidden.contains(i) ? '' : lines[i]]
      .join('\n');
}

void _collect(List<md.Node> nodes, Set<md.Node> into) {
  final open = [...nodes];
  while (open.isNotEmpty) {
    final node = open.removeLast();
    if (into.add(node) && node is md.Element) open.addAll(node.children ?? []);
  }
}

/// Lines the parser took for one definition or footnote: the number of its
/// [name], how many of them stand [above] the one with it, and all [lines].
typedef _Read = ({int name, int above, int lines});

/// What a [parse] of `parser` took, by the number in it.
({md.Node? node, _Read? read}) _reading(
  md.BlockParser parser,
  md.Node? Function() parse,
) {
  final from = _position(parser);
  final node = parse();
  final to = _position(parser);
  for (var i = from; i < to; i++) {
    final name = _number.firstMatch(parser.lines[i].content);
    if (name == null) continue;
    return (
      node: node,
      read: (name: int.parse(name[1]!), above: i - from, lines: to - from),
    );
  }
  return (node: node, read: null);
}

/// Where [parser] stands, looked for from where it last stood.
int _position(md.BlockParser parser) {
  if (parser.isDone) return parser.lines.length;
  var at = _last[parser] ?? 0;
  while (!identical(parser.lines[at], parser.current)) {
    at++;
  }
  return _last[parser] = at;
}

final _last = Expando<int>();

class _Definitions extends md.LinkReferenceDefinitionSyntax {
  final List<_Read> read = [];

  @override
  md.Node? parse(md.BlockParser parser) {
    final (:node, read: found) = _reading(parser, () => super.parse(parser));
    if (found != null) read.add(found);
    return node;
  }
}

class _Footnotes extends md.FootnoteDefSyntax {
  final List<(md.Node, _Read)> read = [];

  @override
  md.Node? parse(md.BlockParser parser) {
    final (:node, read: found) = _reading(parser, () => super.parse(parser));
    if (node != null && found != null) read.add((node, found));
    return node;
  }
}

const _mark = '\uE0FF';
final _number = RegExp('$_mark(\\d+)$_mark');
final _blockPutAway = RegExp('\u0000[^\u0000\\n]*\u0001\u0000');

/// The end of a name that is followed by a colon: of a footnote's (1) or of
/// another that is not blank (2).
final _names = RegExp(r'\\[\s\S]|(\[\^[^\] \r\n\x00\t]+\]:)|\[\s*\]:|(\]:)');

/// The start of a line in a quote or a list.
const _containers = r'(?: {0,3}(?:(?:>|(?:[-*+]|\d{1,9}[.)])[ \t])[ \t]*)+)?';
final _contained = RegExp(r'[ \t]*(?:>|(?:[-*+]|\d{1,9}[.)])[ \t])');

/// A blank, or the next line, which may be in a quote.
const _gap = r'(?:[ \t]+|[ \t]*\n[ \t>]*(?![ \t>]*\n))';

/// What may be a definition at the end of a text, where it may not be all
/// there yet.
final _unfinished = RegExp(
  '^$_containers[ \\t]*\\[(?:(?:[^\\]\\\\\\n]|\\\\.|$_inTitle)*|'
  '(?:[^\\]\\\\\\n]|\\\\.|$_inTitle)+\\]'
  '(?::$_gap?(?:<[^>\\n]*|(?:<[^>\\n]*>|(?:\\\\.|[^\\s<\\\\])(?:\\\\.|[^\\s\\\\])*)?'
  '(?:$_gap(?:"(?:[^"\\\\\\n]|\\\\.|$_inTitle)*"?|'
  '\'(?:[^\'\\\\\\n]|\\\\.|$_inTitle)*\'?|'
  '\\((?:[^()\\\\\\n]|\\\\.|$_inTitle)*\\)?)?)?[ \\t]*))?)(?![\\s\\S])',
  multiLine: true,
);

/// A line's end in a title, which ends with its paragraph.
const _inTitle = r'\n(?![ \t]*\n)';
final _marker = RegExp(r'\]:[ \t]*#?[ \t]*$');
